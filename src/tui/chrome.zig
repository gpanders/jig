//! Default TUI footer rows, editor borders, and chrome template expansion.

const std = @import("std");
const Allocator = std.mem.Allocator;

const content = @import("../protocol/content.zig");
const ui_status = @import("../protocol/status.zig");
const Status = ui_status.Status;
const writeTokens = ui_status.writeTokens;
const tui_icons = @import("icons.zig");
const tui_options = @import("options.zig");
const ui_spinner = @import("spinner.zig");
const row_view = @import("view/row.zig");

/// Segments laid out across one row.
pub const Row = []const row_view.Segment;

const Span = row_view.Span;

const max_group_depth: u8 = 16;

/// Expands `row` templates against `status`.
pub fn expandRow(arena: Allocator, row: tui_options.Row, status: Status) Allocator.Error!Row {
    const out = try arena.alloc(row_view.Segment, row.segments.len);
    for (row.segments, out) |segment, *slot| {
        slot.* = try expandSegment(arena, segment, status);
    }
    return out;
}

/// Expands all template spans in `segment` against `status`.
pub fn expandSegment(arena: Allocator, segment: tui_options.Segment, status: Status) Allocator.Error!row_view.Segment {
    var spans: std.ArrayList(Span) = .empty;
    for (segment) |item| {
        var style = item.span.style;
        if (item.role_template) |role_tmpl| {
            var role_spans: std.ArrayList(Span) = .empty;
            try expandText(arena, role_tmpl, .{}, status, &role_spans);
            const resolved = if (role_spans.items.len == 1) role_spans.items[0].text else "";
            style.role = content.Role.parse(resolved) orelse .normal;
        }
        if (item.animation != .none) {
            try spans.append(arena, .{
                .text = try arena.dupe(u8, item.span.text),
                .style = style,
                .animation = item.animation,
            });
        } else {
            try expandText(arena, item.span.text, style, status, &spans);
        }
    }
    return spans.items;
}

/// Expands a chrome template string (`$var`, `${var}`, conditional `(...)`,
/// `\` escapes) into `out` with `base_style`.
pub fn expandText(
    arena: Allocator,
    template: []const u8,
    base_style: content.Style,
    status: Status,
    out: *std.ArrayList(Span),
) Allocator.Error!void {
    const matched = try matchParens(arena, template);
    const result = try evalSlice(arena, template, matched, 0, false, base_style, status, max_group_depth);
    try out.appendSlice(arena, result.spans);
}

/// Precomputes whether each `(` in `src` has a matching `)` so unclosed groups
/// never trigger exponential backtracking.
fn matchParens(arena: Allocator, src: []const u8) Allocator.Error![]const bool {
    const has_close = try arena.alloc(bool, src.len);
    @memset(has_close, false);
    var opens: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == '\\' and i + 1 < src.len) {
            const next = src[i + 1];
            if (next == '$' or next == '(' or next == ')' or next == '\\') {
                i += 2;
                continue;
            }
        }
        if (ch == '(') {
            try opens.append(arena, i);
        } else if (ch == ')' and opens.items.len > 0) {
            has_close[opens.pop().?] = true;
        }
        i += 1;
    }
    return has_close;
}

/// Expands a window title template against `status` and strips control
/// characters before OSC 2. Returns null when `template` is empty (disabling
/// title updates) or when both the expansion and cwd fallback are empty.
pub fn expandTitle(
    arena: Allocator,
    template: []const u8,
    status: Status,
) Allocator.Error!?[]const u8 {
    if (template.len == 0) return null;
    var spans: std.ArrayList(Span) = .empty;
    try expandText(arena, template, .{}, status, &spans);
    var raw: std.ArrayList(u8) = .empty;
    for (spans.items) |span| {
        if (span.plainText()) |text| try raw.appendSlice(arena, text);
    }
    const candidate = if (raw.items.len > 0) raw.items else if (status.cwd.len > 0) blk: {
        const base = std.Io.Dir.path.basename(status.cwd);
        break :blk if (base.len > 0) base else status.cwd;
    } else "";
    if (candidate.len == 0) return null;
    const clean = try stripControl(arena, candidate);
    return if (clean.len > 0) clean else null;
}

fn stripControl(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const byte = text[i];
        if (byte < 0x20 or byte == 0x7f) {
            i += 1;
            continue;
        }
        // UTF-8 C1 control characters U+0080..U+009F encode as 0xC2 0x80..0x9F.
        if (byte == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f) {
            i += 2;
            continue;
        }
        try out.append(arena, byte);
        i += 1;
    }
    return out.items;
}

const EvalResult = struct {
    end: usize,
    closed: bool,
    has_var: bool,
    truthy: bool,
    spans: []const Span,
};

fn evalSlice(
    arena: Allocator,
    src: []const u8,
    has_close: []const bool,
    start: usize,
    in_group: bool,
    base_style: content.Style,
    status: Status,
    depth: u8,
) Allocator.Error!EvalResult {
    var spans: std.ArrayList(Span) = .empty;
    var literal: std.ArrayList(u8) = .empty;
    var has_var = false;
    var truthy = false;
    var i = start;

    while (i < src.len) {
        const ch = src[i];
        if (ch == '\\' and i + 1 < src.len) {
            const next = src[i + 1];
            if (next == '$' or next == '(' or next == ')' or next == '\\') {
                try literal.append(arena, next);
                i += 2;
                continue;
            }
        }
        if (in_group and ch == ')') {
            try flushLiteral(arena, &literal, base_style, &spans);
            return .{ .end = i + 1, .closed = true, .has_var = has_var, .truthy = truthy, .spans = spans.items };
        }
        if (ch == '(' and depth > 0 and has_close[i]) {
            const child = try evalSlice(arena, src, has_close, i + 1, true, base_style, status, depth - 1);
            if (!child.closed) {
                try literal.append(arena, '(');
                i += 1;
                continue;
            }
            i = child.end;
            if (!child.has_var) {
                try literal.append(arena, '(');
                try appendSpans(arena, &literal, base_style, &spans, child.spans);
                try literal.append(arena, ')');
            } else {
                has_var = true;
                if (child.truthy) {
                    truthy = true;
                    try appendSpans(arena, &literal, base_style, &spans, child.spans);
                }
            }
            continue;
        }
        if (ch == '$') {
            if (parseVarName(src, i)) |parsed| {
                has_var = true;
                i = parsed.end;
                var resolved = try resolveVar(arena, parsed.name, status);
                if (parsed.filter) |filter| resolved = try applyFilter(arena, filter, resolved, status);
                switch (resolved) {
                    .empty => {},
                    .text => |value| {
                        truthy = true;
                        try literal.appendSlice(arena, value);
                    },
                    .spans => |list| {
                        truthy = true;
                        try flushLiteral(arena, &literal, base_style, &spans);
                        for (list) |item| {
                            var span: Span = .{
                                .text = item.span.text,
                                .style = item.span.style,
                                .animation = item.animation,
                            };
                            if (span.style.role == .normal) span.style.role = base_style.role;
                            span.style.bold = span.style.bold or base_style.bold;
                            span.style.italic = span.style.italic or base_style.italic;
                            try spans.append(arena, span);
                        }
                    },
                    .icon_text => |item| {
                        truthy = true;
                        try flushLiteral(arena, &literal, base_style, &spans);
                        try spans.append(arena, .{
                            .text = item.text,
                            .style = base_style,
                            .icon = item.icon,
                            .fallback = item.fallback,
                        });
                    },
                    .spinner => {
                        truthy = true;
                        try flushLiteral(arena, &literal, base_style, &spans);
                        try spans.append(arena, .{
                            .text = ui_spinner.default.frames,
                            .style = base_style,
                            .animation = .{ .frames = ui_spinner.default.interval_ms },
                        });
                    },
                }
                continue;
            }
        }
        try literal.append(arena, ch);
        i += 1;
    }

    try flushLiteral(arena, &literal, base_style, &spans);
    return .{ .end = i, .closed = false, .has_var = has_var, .truthy = truthy, .spans = spans.items };
}

fn flushLiteral(
    arena: Allocator,
    literal: *std.ArrayList(u8),
    style: content.Style,
    spans: *std.ArrayList(Span),
) Allocator.Error!void {
    if (literal.items.len == 0) return;
    try spans.append(arena, .{ .text = try literal.toOwnedSlice(arena), .style = style });
}

fn appendSpans(
    arena: Allocator,
    literal: *std.ArrayList(u8),
    base_style: content.Style,
    spans: *std.ArrayList(Span),
    added: []const Span,
) Allocator.Error!void {
    for (added) |span| {
        if (span.animation == .none and span.icon == null and std.meta.eql(span.style, base_style)) {
            try literal.appendSlice(arena, span.text);
        } else {
            try flushLiteral(arena, literal, base_style, spans);
            try spans.append(arena, .{
                .text = try arena.dupe(u8, span.text),
                .style = span.style,
                .resolved = span.resolved,
                .animation = span.animation,
                .icon = span.icon,
                .fallback = span.fallback,
            });
        }
    }
}

const ParsedVar = struct { name: []const u8, filter: ?[]const u8 = null, end: usize };

fn parseVarName(src: []const u8, dollar: usize) ?ParsedVar {
    if (dollar + 1 >= src.len) return null;
    if (src[dollar + 1] == '{') {
        const close = std.mem.findScalarPos(u8, src, dollar + 2, '}') orelse return null;
        const inner = src[dollar + 2 .. close];
        const bar = std.mem.findScalar(u8, inner, '|');
        const name = inner[0 .. bar orelse inner.len];
        if (!isValidVarName(name)) return null;
        const filter = if (bar) |at| inner[at + 1 ..] else null;
        return .{ .name = name, .filter = filter, .end = close + 1 };
    }
    const first = src[dollar + 1];
    if (!std.ascii.isAlphabetic(first) and first != '_') return null;
    var end = dollar + 2;
    while (end < src.len) : (end += 1) {
        const c = src[end];
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.') break;
    }
    while (end > dollar + 1 and src[end - 1] == '.') end -= 1;
    return .{ .name = src[dollar + 1 .. end], .end = end };
}

fn isValidVarName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    if (name[name.len - 1] == '.') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.') return false;
    }
    return true;
}

const VarValue = union(enum) {
    empty,
    text: []const u8,
    icon_text: struct { icon: []const u8, text: []const u8, fallback: []const u8 = "" },
    spans: tui_options.Segment,
    spinner,
};

fn resolveVar(arena: Allocator, name: []const u8, status: Status) Allocator.Error!VarValue {
    if (std.mem.eql(u8, name, "cwd")) {
        if (status.cwd.len == 0) return .empty;
        return .{ .text = try tildePath(arena, status.cwd, status.home) };
    }
    if (std.mem.eql(u8, name, "title")) {
        return if (status.title.len > 0) .{ .text = status.title } else .empty;
    }
    if (std.mem.eql(u8, name, "model")) {
        return if (status.model.len > 0) .{ .text = status.model } else .empty;
    }
    if (std.mem.eql(u8, name, "thinking")) {
        return if (status.level) |level| .{ .text = @tagName(level) } else .empty;
    }
    if (std.mem.eql(u8, name, "spinner")) {
        return if (status.activity != null) .spinner else .empty;
    }
    if (std.mem.eql(u8, name, "activity.text")) {
        return if (status.activity) |act| if (act.text.len > 0) .{ .text = act.text } else .empty else .empty;
    }
    if (std.mem.eql(u8, name, "activity.progress")) {
        const act = status.activity orelse return .empty;
        const progress = act.progress orelse return .empty;
        return .{ .text = try arena.print("{d}", .{progress}) };
    }
    if (std.mem.eql(u8, name, "run.started")) {
        const started = status.run_started_ms orelse return .empty;
        return .{ .text = try arena.print("{d}", .{started}) };
    }
    if (std.mem.eql(u8, name, "keys")) {
        return if (status.keys.len > 0) .{ .text = status.keys } else .empty;
    }
    if (std.mem.eql(u8, name, "mode")) {
        return if (status.mode.len > 0) .{ .text = status.mode } else .empty;
    }
    if (std.mem.eql(u8, name, "jobs")) {
        return if (status.jobs > 0) .{ .text = try arena.print("{d}", .{status.jobs}) } else .empty;
    }
    if (std.mem.startsWith(u8, name, "usage.")) {
        return resolveUsageVar(arena, name["usage.".len..], status);
    }
    if (std.mem.startsWith(u8, name, "var.")) {
        const key = name["var.".len..];
        return resolvePublished(arena, status.agent_vars.get(key) orelse status.vars.get(key) orelse return .empty);
    }
    return .empty;
}

/// The text of a string, number or bool, or the spans of a segment.
fn resolvePublished(arena: Allocator, json: []const u8) Allocator.Error!VarValue {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .empty,
    };
    switch (value) {
        .null => return .empty,
        .string => |text| return if (text.len > 0) .{ .text = text } else .empty,
        .bool => |flag| return .{ .text = if (flag) "true" else "false" },
        .integer, .float, .number_string => return .{ .text = json },
        .array, .object => {
            const segment = try tui_options.readValue(arena, value) orelse return .empty;
            return if (segment.len > 0) .{ .spans = segment } else .empty;
        },
    }
}

/// `elapsed` shows a time in Unix milliseconds as the duration since then.
/// `tokens` shows a count of tokens in short form.
fn applyFilter(arena: Allocator, filter: []const u8, value: VarValue, status: Status) Allocator.Error!VarValue {
    const text = switch (value) {
        .text => |text| text,
        else => return .empty,
    };
    const number = std.fmt.parseInt(i64, text, 10) catch return .empty;
    if (std.mem.eql(u8, filter, "elapsed")) {
        const ms = status.now_ms - number;
        if (status.changes_at) |at| {
            const next = status.now_ms + std.time.ms_per_s - @mod(ms, std.time.ms_per_s);
            at.* = @min(at.* orelse next, next);
        }
        return .{ .text = try ui_status.formatElapsed(arena, ms) };
    }
    if (std.mem.eql(u8, filter, "tokens")) {
        if (number < 0) return .empty;
        var out: std.Io.Writer.Allocating = .init(arena);
        writeTokens(&out.writer, @intCast(number)) catch return error.OutOfMemory;
        return .{ .text = out.written() };
    }
    return .empty;
}

fn resolveUsageVar(arena: Allocator, field: []const u8, status: Status) Allocator.Error!VarValue {
    if (std.mem.eql(u8, field, "input")) return formatTokens(arena, status.usage.input);
    if (std.mem.eql(u8, field, "output")) return formatTokens(arena, status.usage.output);
    if (std.mem.eql(u8, field, "cache_read")) return formatTokens(arena, status.usage.cache_read);
    if (std.mem.eql(u8, field, "cache_write")) return formatTokens(arena, status.usage.cache_write);
    if (std.mem.eql(u8, field, "cache_hit")) {
        const hit = ui_status.cacheHit(status.usage) orelse return .empty;
        return .{ .text = try arena.print("{d}", .{@as(u64, @intFromFloat(@floor(hit * 100)))}) };
    }
    if (std.mem.eql(u8, field, "cost")) {
        if (!(status.cost.usd > 0)) return .empty;
        const suffix = if (status.cost.unpriced > 0) "+" else "";
        return .{ .text = try arena.print("{d:.3}{s}", .{ status.cost.usd, suffix }) };
    }
    if (std.mem.startsWith(u8, field, "context.")) {
        const context = status.context orelse return .empty;
        std.debug.assert(context.window > 0);
        const sub = field["context.".len..];
        if (std.mem.eql(u8, sub, "tokens")) return formatTokens(arena, context.tokens);
        if (std.mem.eql(u8, sub, "window")) return formatTokens(arena, context.window);
        const percent = @as(f64, @floatFromInt(context.tokens)) * 100 / @as(f64, @floatFromInt(context.window));
        if (std.mem.eql(u8, sub, "percent")) {
            return .{ .text = try arena.print("{d:.1}", .{percent}) };
        }
        if (std.mem.eql(u8, sub, "pill")) {
            return .{ .icon_text = .{
                .icon = tui_icons.pillName(percent),
                .text = "",
                .fallback = tui_icons.pillFallback(percent),
            } };
        }
        if (std.mem.eql(u8, sub, "ring")) {
            return .{ .icon_text = .{
                .icon = tui_icons.ringName(percent),
                .text = "",
            } };
        }
        if (std.mem.eql(u8, sub, "role")) {
            const role: content.Role = if (percent > 90) .err else if (percent > 70) .warning else .normal;
            return .{ .text = role.name() };
        }
    }
    return .empty;
}

fn formatTokens(arena: Allocator, count: u64) Allocator.Error!VarValue {
    if (count == 0) return .empty;
    var out: std.Io.Writer.Allocating = .init(arena);
    writeTokens(&out.writer, count) catch return error.OutOfMemory;
    return .{ .text = out.written() };
}

/// `path` with `~` in place of the home directory at its start.
fn tildePath(arena: Allocator, path: []const u8, home: ?[]const u8) Allocator.Error![]const u8 {
    const prefix = std.mem.trimEnd(u8, home orelse return path, "/");
    if (prefix.len == 0 or !std.mem.startsWith(u8, path, prefix)) return path;
    const rest = path[prefix.len..];
    if (rest.len == 0) return "~";
    if (rest[0] != '/') return path;
    return std.mem.concat(arena, u8, &.{ "~", rest });
}

const testing = std.testing;

fn expectTemplateRows(expected: []const []const []const u8, templates: []const tui_options.Row, status: Status) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(expected.len, templates.len);
    for (expected, templates) |expected_row, template_row| {
        const row = try expandRow(arena, template_row, status);
        try testing.expectEqual(expected_row.len, row.len);
        for (expected_row, row) |text, segment| {
            try testing.expectEqualStrings(text, try row_view.plain(arena, segment));
        }
    }
}

const sample: Status = .{
    .model = "fake/model",
    .cwd = "/work",
    .usage = .{ .input = 12_000, .output = 1_200, .cache_read = 8_300 },
    .cost = .{ .usd = 0.0123 },
    .context = .{ .tokens = 45_000, .window = 1_048_576 },
};

const full_footer: []const tui_options.Row = &.{
    .{ .segments = &.{&.{.{ .span = .{ .text = "$cwd" } }}} },
    .{ .segments = &.{
        &.{
            .{ .span = .{
                .text = "(↑$usage.input )(↓$usage.output )(R$usage.cache_read )" ++
                    "(W$usage.cache_write )(\\$$usage.cost )",
            } },
            .{
                .span = .{ .text = "($usage.context.percent%/$usage.context.window)" },
                .role_template = "$usage.context.role",
            },
        },
        &.{.{ .span = .{ .text = "$model( • $thinking)" } }},
    } },
};

test "the default footer is empty and default borders show only activity and spinner" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var status = sample;
    status.mode = "transcript";
    status.keys = "ctrl+s";

    try testing.expectEqual(@as(usize, 0), tui_options.default_footer.len);
    try expectEditor(&.{""}, &.{}, status);

    status.activity = .{ .text = "Working" };
    try expectEditor(&.{"  Working "}, &.{}, status);
    const working = (try expandRow(arena, tui_options.default_editor.top, status))[0];
    try testing.expectEqual(@as(usize, 3), working.len);
    try testing.expect(working[1].animation == .frames and working[0].animation == .none);

    status.activity = .{ .text = "Downloading model catalog", .progress = 45 };
    try expectEditor(&.{"  Downloading model catalog (45%) "}, &.{}, status);
}

test "templates expand cwd, usage, context fullness, model and level" {
    try expectTemplateRows(
        &.{ &.{"/work"}, &.{ "", "fake/model" } },
        full_footer,
        .{ .model = "fake/model", .cwd = "/work" },
    );
    try expectTemplateRows(
        &.{ &.{"/work"}, &.{ "↑12k ↓1.2k R8.3k $0.012 4.3%/1M", "fake/model" } },
        full_footer,
        sample,
    );
    try expectTemplateRows(
        &.{ &.{"/work"}, &.{ "", "fake/model • high" } },
        full_footer,
        .{ .model = "fake/model", .level = .high, .cwd = "/work" },
    );
    try expectTemplateRows(
        &.{ &.{"/work"}, &.{ "↑12k ↓1.2k R8.3k $0.012 4.3%/1M", "fake/model" } },
        full_footer,
        sample,
    );

    var status = sample;
    status.cost.unpriced = 2;
    try expectTemplateRows(
        &.{ &.{"/work"}, &.{ "↑12k ↓1.2k R8.3k $0.012+ 4.3%/1M", "fake/model" } },
        full_footer,
        status,
    );

    status.usage = .{ .output = 7, .cache_write = 2_000_000 };
    status.cost = .{ .unpriced = 1 };
    status.context = null;
    try expectTemplateRows(&.{ &.{"/work"}, &.{ "↓7 W2M ", "fake/model" } }, full_footer, status);
    status.usage = .{};
    status.cost = .{};
    status.context = sample.context;
    try expectTemplateRows(&.{ &.{"/work"}, &.{ "4.3%/1M", "fake/model" } }, full_footer, status);
}

test "cwd template shows the home directory as ~" {
    const cwd_row: []const tui_options.Row = &.{.{ .segments = &.{&.{.{ .span = .{ .text = "$cwd" } }}} }};
    const cases = [_]struct { ?[]const u8, []const u8, []const u8 }{
        .{ "/home/u", "/home/u", "~" },
        .{ "/home/u", "/home/u/src/jig", "~/src/jig" },
        .{ "/home/u/", "/home/u/src", "~/src" },
        .{ "/work", "/workspace", "/workspace" },
        .{ null, "/home/u", "/home/u" },
        .{ "", "/home/u", "/home/u" },
    };
    for (cases) |case| {
        try expectTemplateRows(
            &.{&.{case[2]}},
            cwd_row,
            .{ .model = "fake/model", .cwd = case[1], .home = case[0] },
        );
    }
}

fn expectEditor(top: []const []const u8, bottom: []const []const u8, status: Status) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const made = [2]Row{
        try expandRow(arena, tui_options.default_editor.top, status),
        try expandRow(arena, tui_options.default_editor.bottom, status),
    };
    try testing.expectEqual(top.len, made[0].len);
    for (top, made[0]) |text, segment| {
        try testing.expectEqualStrings(text, try row_view.plain(arena, segment));
    }
    try testing.expectEqual(bottom.len, made[1].len);
    for (bottom, made[1]) |text, segment| {
        try testing.expectEqualStrings(text, try row_view.plain(arena, segment));
    }
}

test "templates expand mode and keys" {
    const status_row: tui_options.Row = .{ .segments = &.{
        &.{.{ .span = .{ .text = "( $mode )", .style = .{ .role = .accent, .bold = true } } }},
        &.{.{ .span = .{ .text = "( $keys )", .style = .{ .role = .hint } } }},
    } };

    try expectTemplateRows(&.{&.{ "", "" }}, &.{status_row}, sample);

    var status = sample;
    status.mode = "transcript";
    status.keys = "ctrl+s";

    try expectTemplateRows(&.{&.{ " transcript ", " ctrl+s " }}, &.{status_row}, status);
}

test "many unclosed parentheses expand in linear time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const many: []const u8 = &(@as([64]u8, @splat('(')) ++ "ok".*);
    var spans: std.ArrayList(Span) = .empty;
    try expandText(arena, many, .{}, sample, &spans);
    try testing.expectEqualStrings(many, try row_view.plain(arena, spans.items));
}

test "role template warns about a context that is nearly full" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_]struct { u64, content.Role }{ .{ 45_000, .normal }, .{ 800_000, .warning }, .{ 1_000_000, .err } }) |case| {
        var status = sample;
        status.context.?.tokens = case[0];
        const used = (try expandRow(arena_state.allocator(), full_footer[1], status))[0];
        try testing.expectEqual(case[1], used[used.len - 1].style.role);
        try testing.expectEqual(content.Role.normal, used[0].style.role);
    }
}

test "chrome templates handle conditional groups, literal parens, escapes, braces, and cache hit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "(12s) [prod] $5", "(12s) [prod] $5" },
        .{ "${model}.", "fake/model." },
        .{ "$model.", "fake/model." },
        .{ "\\$model \\($model\\) \\\\", "$model (fake/model) \\" },
        .{ "(cache $usage.cache_hit%)", "cache 40%" },
        .{ "($unknown_var)", "" },
        .{ "unmatched (paren $model", "unmatched (paren fake/model" },
        .{ "( $spinner $activity.text )(12s) ", "(12s) " },
    };
    for (cases) |case| {
        var spans: std.ArrayList(Span) = .empty;
        try expandText(arena, case[0], .{}, sample, &spans);
        try testing.expectEqualStrings(case[1], try row_view.plain(arena, spans.items));
    }
}

test "title template variable and expandTitle fallback and sanitization" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // $title expands to empty when unset so conditional groups collapse.
    var spans: std.ArrayList(Span) = .empty;
    try expandText(arena, "($title)", .{}, sample, &spans);
    try testing.expectEqualStrings("", try row_view.plain(arena, spans.items));

    var titled = sample;
    titled.title = "Ship titles";
    spans.clearRetainingCapacity();
    try expandText(arena, "($title)", .{}, titled, &spans);
    try testing.expectEqualStrings("Ship titles", try row_view.plain(arena, spans.items));

    // Empty window_title disables OSC 2.
    try testing.expectEqual(@as(?[]const u8, null), try expandTitle(arena, "", titled));
    // Non-empty template expands $title when set.
    try testing.expectEqualStrings("Ship titles", (try expandTitle(arena, "$title", titled)).?);
    // Non-empty template expanding to empty falls back to cwd basename.
    try testing.expectEqualStrings("work", (try expandTitle(arena, "$title", sample)).?);
    // Control characters (C0, DEL, C1) are stripped.
    var dirty = sample;
    dirty.title = "a\x00\x1b\x07\n\r\x7f\xc2\x9bb";
    try testing.expectEqualStrings("ab", (try expandTitle(arena, "$title", dirty)).?);

    var pulsed = titled;
    try pulsed.vars.put(arena, "badge", "[[\"LIVE\",{\"pulse\":1.4}]]");
    try testing.expectEqualStrings("LIVE Ship titles", (try expandTitle(arena, "$var.badge $spinner$title", pulsed)).?);
}

test "a template inserts a published value by its name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var status = sample;
    try status.vars.put(arena, "branch", "\"main\"");
    try status.vars.put(arena, "count", "3");
    try status.vars.put(arena, "ratio", "0.5");
    try status.vars.put(arena, "dirty", "true");
    try status.vars.put(arena, "empty", "\"\"");
    try status.vars.put(arena, "nothing", "null");
    try status.vars.put(arena, "template", "\"$model\"");
    try status.vars.put(arena, "styled", "[\"ok\",[\"!\",{\"role\":\"warning\"}]]");

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "$var.branch", "main" },
        .{ "${var.count} ${var.ratio}", "3 0.5" },
        .{ "$var.dirty", "true" },
        .{ "($var.missing)($var.nothing)($var.empty)", "" },
        .{ "$var.template", "$model" },
        .{ "[$var.styled]", "[ok!]" },
    };
    for (cases) |case| {
        var spans: std.ArrayList(Span) = .empty;
        try expandText(arena, case[0], .{}, status, &spans);
        try testing.expectEqualStrings(case[1], try row_view.plain(arena, spans.items));
    }

    var spans: std.ArrayList(Span) = .empty;
    try expandText(arena, "$var.styled", .{ .bold = true }, status, &spans);
    try testing.expectEqual(2, spans.items.len);
    try testing.expectEqual(content.Role.warning, spans.items[1].style.role);
    try testing.expect(spans.items[1].style.bold);
}

test "a filter shows a time as the duration since then or a number as tokens" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var changes_at: ?i64 = null;
    var status = sample;
    status.now_ms = 200_500;
    status.run_started_ms = 75_000;
    status.changes_at = &changes_at;
    try status.vars.put(arena, "count", "12345");
    try status.vars.put(arena, "name", "\"abc\"");

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "${run.started|elapsed}", "2m 05s" },
        .{ "${var.count|tokens}", "12k" },
        .{ "(${var.name|tokens})(${var.missing|elapsed})(${model|unknown})", "" },
    };
    for (cases) |case| {
        var spans: std.ArrayList(Span) = .empty;
        try expandText(arena, case[0], .{}, status, &spans);
        try testing.expectEqualStrings(case[1], try row_view.plain(arena, spans.items));
    }
    try testing.expectEqual(201_000, changes_at);

    changes_at = null;
    status.run_started_ms = null;
    var spans: std.ArrayList(Span) = .empty;
    try expandText(arena, "(${run.started|elapsed})", .{}, status, &spans);
    try testing.expectEqualStrings("", try row_view.plain(arena, spans.items));
    try testing.expectEqual(null, changes_at);
}

test "template variable jobs hides when zero and formats the running count" {
    const row: []const tui_options.Row = &.{.{ .segments = &.{&.{.{ .span = .{ .text = "($jobs bg)" } }}} }};
    var status = sample;
    status.jobs = 0;
    try expectTemplateRows(&.{&.{""}}, row, status);
    status.jobs = 3;
    try expectTemplateRows(&.{&.{"3 bg"}}, row, status);
}

test "conditional groups preserve context pill icon and fallback while percent is plain text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var empty_ctx = sample;
    empty_ctx.context = null;
    var empty_spans: std.ArrayList(Span) = .empty;
    try expandText(arena, "( $usage.context.pill)", .{}, empty_ctx, &empty_spans);
    try testing.expectEqual(@as(usize, 0), empty_spans.items.len);

    var ring_spans: std.ArrayList(Span) = .empty;
    try expandText(arena, "( $usage.context.ring)", .{}, sample, &ring_spans);
    try testing.expectEqual(@as(usize, 2), ring_spans.items.len);
    try testing.expectEqualStrings(" ", ring_spans.items[0].text);
    try testing.expectEqualStrings("", ring_spans.items[1].text);
    try testing.expectEqualStrings("ring-1", ring_spans.items[1].icon orelse "");

    var pill_spans: std.ArrayList(Span) = .empty;
    try expandText(arena, "( $usage.context.pill)", .{}, sample, &pill_spans);
    try testing.expectEqual(@as(usize, 2), pill_spans.items.len);
    try testing.expectEqualStrings(" ", pill_spans.items[0].text);
    try testing.expectEqual(@as(?[]const u8, null), pill_spans.items[0].icon);
    try testing.expectEqualStrings("", pill_spans.items[1].text);
    try testing.expectEqualStrings("pill-1", pill_spans.items[1].icon orelse "");
    try testing.expectEqualStrings("\u{2501}\u{2500}\u{2500}\u{2500}", pill_spans.items[1].fallback);

    var pct_spans: std.ArrayList(Span) = .empty;
    try expandText(arena, "$usage.context.percent%", .{}, sample, &pct_spans);
    try testing.expectEqual(@as(usize, 1), pct_spans.items.len);
    try testing.expectEqual(@as(?[]const u8, null), pct_spans.items[0].icon);
    try testing.expectEqualStrings("4.3%", pct_spans.items[0].text);
}
