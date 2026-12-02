//! The benchmarks. Each one builds its fixture, then measures the work.

const std = @import("std");

const harness = @import("harness.zig");
const http = @import("../src/providers/http.zig");
const chat_completions = @import("../src/providers/chat_completions.zig");
const anthropic_messages = @import("../src/providers/anthropic_messages.zig");
const Journal = @import("../src/Journal.zig");
const extension = @import("../src/extension.zig");
const markdown = @import("../src/tui/markdown.zig");
const models = @import("../src/models.zig");
const prompt = @import("../src/prompt.zig");
const protocol = @import("../src/protocol.zig");
const provider = @import("../src/provider.zig");
const registry = @import("../src/registry.zig");
const tools = @import("../src/tools.zig");
const wire = @import("../src/wire.zig");

const Harness = harness.Harness;
const Result = harness.Result;
const Allocator = std.mem.Allocator;

/// A session id of the shape jig writes.
const session_id = "20260102T030405-0123abcd";
const model = "bench";
/// Where the fixtures are written. The build directory is not in the source.
const fixture_dir = "zig-out/bench";
/// The longest file that `Journal.read` accepts here.
const file_limit = 1 << 30;

/// A tool result of this many bytes is like the ones jig writes.
const result_bytes = 100 * 1024;
/// How many lines the markdown fixture holds.
const markdown_lines = 2000;
/// The system prompt of the request fixture, in bytes.
const system_bytes = 8 * 1024;
/// How many tools the request fixture offers.
const tool_count = 10;
/// How many messages the request fixture holds.
const message_count = 30;
/// A message of the request fixture, in bytes.
const message_bytes = 512;

pub fn journalOpen1(h: *Harness) !Result {
    return journalOpen(h, 1 << 20);
}

pub fn journalOpen8(h: *Harness) !Result {
    return journalOpen(h, 8 << 20);
}

pub fn journalOpen32(h: *Harness) !Result {
    return journalOpen(h, 32 << 20);
}

const Open = struct {
    h: *Harness,
    dir: std.Io.Dir,
};

fn journalOpen(h: *Harness, bytes: usize) !Result {
    const dir = try openFixtureDir(h);
    defer removeFixtureDir(h, dir);
    try writeSession(h, dir, bytes);
    var ctx: Open = .{ .h = h, .dir = dir };
    return h.measure(&ctx, openRun);
}

fn openRun(ctx: *Open) !void {
    var file: Journal = undefined;
    const loaded = try file.open(ctx.h.allocator(), ctx.h.io, ctx.dir, session_id, null);
    defer file.close();
    defer loaded.deinit(ctx.h.allocator());
}

pub fn journalRead8(h: *Harness) !Result {
    return journalRead(h, 8 << 20);
}

const Read = struct {
    h: *Harness,
    text: []const u8,
};

/// Reads a session file into its records, as the replay does for the second
/// time at startup.
fn journalRead(h: *Harness, bytes: usize) !Result {
    const dir = try openFixtureDir(h);
    defer removeFixtureDir(h, dir);
    try writeSession(h, dir, bytes);
    const text = try dir.readFileAlloc(
        h.io,
        session_id ++ Journal.extension,
        h.setup,
        .limited(file_limit),
    );
    defer h.setup.free(text);
    var ctx: Read = .{ .h = h, .text = text };
    return h.measure(&ctx, readRun);
}

fn readRun(ctx: *Read) !void {
    var arena_state: std.heap.ArenaAllocator = .init(ctx.h.allocator());
    defer arena_state.deinit();
    const file = try Journal.read(arena_state.allocator(), ctx.text);
    std.mem.doNotOptimizeAway(file.path.len);
}

pub fn wireEncode(h: *Harness) !Result {
    const text = try h.setup.alloc(u8, result_bytes);
    defer h.setup.free(text);
    for (text, 0..) |*byte, index| byte.* = if (index % 64 == 63) '\n' else 'x';
    const runs = try h.setup.alloc(protocol.Block.Run, 16);
    defer h.setup.free(runs);
    for (runs, 0..) |*run, index| run.* = .{
        .start = @intCast(index * (result_bytes / runs.len)),
        .len = @intCast(result_bytes / runs.len),
        .style = .{ .bold = index % 2 == 0 },
    };
    const buffer = try h.setup.alloc(u8, result_bytes * 2);
    defer h.setup.free(buffer);
    var ctx: Encode = .{
        .message = .{ .tool_result = .{
            .call_id = "call-1",
            .is_error = false,
            .summary = .{ .text = "a result" },
            .body = &.{.{ .bundle = .{ .entries = &.{.{
                .mime = "application/vnd.jig.segments+json",
                .value = .{ .segments = .{ .text = text, .runs = runs } },
            }} } }},
            .time = 0,
        } },
        .buffer = buffer,
    };
    return h.measure(&ctx, encodeRun);
}

const Encode = struct {
    message: protocol.Message,
    buffer: []u8,
};

fn encodeRun(ctx: *Encode) !void {
    var discarding = std.Io.Writer.Discarding.init(ctx.buffer);
    try wire.writeMessage(&discarding.writer, ctx.message);
    std.mem.doNotOptimizeAway(discarding.fullCount());
}

pub fn wireDecode(h: *Harness) !Result {
    const text = try h.setup.alloc(u8, result_bytes);
    defer h.setup.free(text);
    for (text, 0..) |*byte, index| byte.* = if (index % 64 == 63) '\n' else 'x';
    const message: protocol.Message = .{ .tool_result = .{
        .call_id = "call-1",
        .is_error = false,
        .summary = .{ .text = "a result" },
        .body = &.{.{ .bundle = .{ .entries = &.{.{ .mime = "text/plain", .value = .{ .text = text } }} } }},
        .time = 0,
    } };
    var encoding: std.Io.Writer.Allocating = .init(h.setup);
    defer encoding.deinit();
    try wire.writeMessage(&encoding.writer, message);
    var ctx: Decode = .{ .h = h, .line = encoding.written() };
    return h.measure(&ctx, decodeRun);
}

const Decode = struct {
    h: *Harness,
    line: []const u8,
};

/// A notification answers no request, so it needs no method of one.
fn noMethod(_: ?*anyopaque, _: protocol.RequestId) ?std.meta.Tag(protocol.Request.Method) {
    return null;
}

fn decodeRun(ctx: *Decode) !void {
    const message = try wire.readMessage(ctx.h.allocator(), ctx.line, .{ .of = noMethod });
    defer message.deinit(ctx.h.allocator());
    std.mem.doNotOptimizeAway(message.tool_result.body.len);
}

pub fn markdownParse(h: *Harness) !Result {
    const text = try markdownFixture(h.setup, markdown_lines);
    defer h.setup.free(text);
    var ctx: Parse = .{ .h = h, .text = text };
    return h.measure(&ctx, parseRun);
}

const Parse = struct {
    h: *Harness,
    text: []const u8,
};

fn parseRun(ctx: *Parse) !void {
    var arena_state: std.heap.ArenaAllocator = .init(ctx.h.allocator());
    defer arena_state.deinit();
    const document = try markdown.parse(arena_state.allocator(), ctx.text, .{});
    std.mem.doNotOptimizeAway(document.blocks.len);
}

pub fn sseChatCompletions(h: *Harness) !Result {
    return sseParse(h, chat_completions.Parser, @embedFile("../src/providers/testdata/model_b_reasoning.sse"));
}

pub fn sseAnthropic(h: *Harness) !Result {
    return sseParse(h, anthropic_messages.Parser, @embedFile("../src/providers/testdata/anthropic_tools.sse"));
}

fn sseParse(h: *Harness, comptime Parser: type, events: []const u8) !Result {
    const Sse = struct {
        h: *Harness,
        events: []const u8,

        const Self = @This();

        fn run(self: *Self) !void {
            var diagnostics: provider.Diagnostics = .{};
            var parser: Parser = .init(self.h.allocator(), &diagnostics);
            defer parser.deinit();
            var recorder: http.Recorder = .{ .gpa = self.h.allocator() };
            defer recorder.deinit();
            try http.feed(self.h.allocator(), &parser, recorder.sink(), self.events);
            std.mem.doNotOptimizeAway(recorder.text.items.len);
        }
    };
    var ctx: Sse = .{ .h = h, .events = events };
    return h.measure(&ctx, Sse.run);
}

/// Encodes the body of one request: a long system prompt, a history of
/// messages and every tool schema.
pub fn requestEncode(h: *Harness) !Result {
    var fixture_state: std.heap.ArenaAllocator = .init(h.setup);
    defer fixture_state.deinit();
    const fixture = fixture_state.allocator();

    const system = try fixture.alloc(u8, system_bytes);
    @memset(system, 's');
    const text = try fixture.alloc(u8, message_bytes);
    @memset(text, 'm');
    const schema = try fixture.dupe(u8, "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}");

    var offered: tools.Set = .empty;
    try offered.ensureTotalCapacity(fixture, tool_count);
    for (0..tool_count) |index| {
        const name = try fixture.print("tool_{d}", .{index});
        offered.putAssumeCapacity(name, .{ .description = text, .parameters_json = schema });
    }

    const messages = try fixture.alloc(provider.Message, message_count);
    for (messages, 0..) |*message, index| {
        message.* = if (index % 2 == 0)
            .{ .user = text }
        else
            .{ .assistant = .{ .text = text, .tool_calls = &.{} } };
    }

    const entry: models.Entry = .{ .name = "bench", .id = "bench", .provider = "bench", .max_output = 16384 };
    const buffer = try h.setup.alloc(u8, 128 * 1024);
    defer h.setup.free(buffer);
    var ctx: Request = .{
        .request = .{
            .system = system,
            .messages = messages,
            .tools = offered,
            .model = &entry,
        },
        .buffer = buffer,
    };
    return h.measure(&ctx, requestRun);
}

const Request = struct {
    request: provider.Request,
    buffer: []u8,
};

fn requestRun(ctx: *Request) !void {
    var discarding = std.Io.Writer.Discarding.init(ctx.buffer);
    try chat_completions.writeBody(&discarding.writer, ctx.request);
    std.mem.doNotOptimizeAway(discarding.fullCount());
}

/// Builds the definition of every built-in tool, as each request does.
pub fn toolDefinitions(h: *Harness) !Result {
    const Definitions = struct {
        h: *Harness,

        const Self = @This();

        fn run(self: *Self) !void {
            var arena_state: std.heap.ArenaAllocator = .init(self.h.allocator());
            defer arena_state.deinit();
            const set = try tools.definitionsOf(arena_state.allocator(), &tools.builtin);
            std.mem.doNotOptimizeAway(set.count());
        }
    };
    var ctx: Definitions = .{ .h = h };
    return h.measure(&ctx, Definitions.run);
}

/// Renders the system prompt of one request: the sections, the tool guides and
/// the text.
pub fn promptRender(h: *Harness) !Result {
    var fixture_state: std.heap.ArenaAllocator = .init(h.setup);
    defer fixture_state.deinit();
    const fixture = fixture_state.allocator();

    const line = try fixture.alloc(u8, 256);
    @memset(line, 'l');
    var sections: std.ArrayList(prompt.Section) = .empty;
    for ([_][]const u8{ "agents", "context", "directory", "docs", "sandbox", "skills" }) |name| {
        const lines = try fixture.alloc([]const u8, 8);
        for (lines) |*item| item.* = line;
        try sections.append(fixture, .{ .name = name, .lines = lines });
    }
    const base_lines = try fixture.alloc([]const u8, 32);
    for (base_lines) |*item| item.* = line;
    const top: prompt.Section = .{ .name = "jig", .lines = base_lines, .sections = sections.items };

    var offered: tools.Set = .empty;
    try offered.ensureTotalCapacity(fixture, 10);
    for (0..10) |index| {
        const name = try fixture.print("tool_{d}", .{index});
        const guides = try fixture.alloc([]const u8, 3);
        for (guides) |*item| item.* = "Prefer the smallest change.";
        offered.putAssumeCapacity(name, .{ .description = "a tool", .parameters_json = "{}", .prompt = guides });
    }

    const Render = struct {
        h: *Harness,
        sections: []const prompt.Section,
        offered: tools.Set,

        const Self = @This();

        fn run(self: *Self) !void {
            var arena_state: std.heap.ArenaAllocator = .init(self.h.allocator());
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const with_tools = try prompt.withTools(arena, self.sections, self.offered);
            const text = try prompt.render(arena, with_tools);
            std.mem.doNotOptimizeAway(text.len);
        }
    };
    var ctx: Render = .{ .h = h, .sections = &.{top}, .offered = offered };
    return h.measure(&ctx, Render.run);
}

/// Writes a session of at least `bytes` bytes into `dir`.
fn writeSession(h: *Harness, dir: std.Io.Dir, bytes: usize) !void {
    var file: Journal = undefined;
    try file.create(h.io, dir, session_id, "/work");
    defer file.close();

    const text = try h.setup.alloc(u8, result_bytes);
    defer h.setup.free(text);
    for (text, 0..) |*byte, index| byte.* = if (index % 64 == 63) '\n' else 'x';

    var written: usize = 0;
    var turn: u32 = 0;
    while (written < bytes) : (turn += 1) {
        var id_buffer: [16]u8 = undefined;
        const call_id = try std.mem.print(&id_buffer, "call-{d}", .{turn});
        _ = try file.user("a question about the code", 0);
        _ = try file.assistant(model, .{
            .text = "an answer",
            .tool_calls = &.{.{ .id = call_id, .name = "read", .args_json = "{\"path\":\"a\"}" }},
        }, &.{}, 0);
        _ = try file.toolResult(
            call_id,
            false,
            text,
            &.{},
            .{ .text = "a result" },
            &.{.{ .bundle = .{ .entries = &.{.{ .mime = "text/plain", .value = .{ .text = text } }} } }},
            0,
        );
        written += text.len * 2;
    }
}

/// A markdown document of `lines` lines with the constructs a reply uses.
fn markdownFixture(gpa: Allocator, lines: usize) ![]u8 {
    var document: std.ArrayList(u8) = .empty;
    errdefer document.deinit(gpa);
    for (0..lines) |index| {
        try document.print(gpa, "{s}", .{switch (index % 8) {
            0 => "## A heading\n\n",
            1 => "A paragraph with `code`, a [link](https://example.com) and *emphasis*.\n\n",
            2 => "- a list item\n",
            3 => "- another item with `code`\n\n",
            4 => "```zig\nconst value = 1;\n```\n\n",
            5 => "> a quote\n\n",
            6 => "| a | b |\n| - | - |\n| 1 | 2 |\n\n",
            else => "A line of text that fills the width of a terminal at eighty columns.\n",
        }});
    }
    return document.toOwnedSlice(gpa);
}

fn openFixtureDir(h: *Harness) !std.Io.Dir {
    return std.Io.Dir.cwd().createDirPathOpen(h.io, fixture_dir, .{});
}

fn removeFixtureDir(h: *Harness, dir: std.Io.Dir) void {
    dir.close(h.io);
    // A fixture that cannot be removed is not worth failing a benchmark over.
    // ziglint-ignore: Z026
    std.Io.Dir.cwd().deleteTree(h.io, fixture_dir) catch {};
}

pub fn turnStartNoHooks(h: *Harness) !Result {
    return turnStartBench(h, 50, "");
}

pub fn turnStartOneHook10(h: *Harness) !Result {
    return turnStartBench(h, 10, "jig.on('turn_start', function(_, _) end)");
}

pub fn turnStartOneHook50(h: *Harness) !Result {
    return turnStartBench(h, 50, "jig.on('turn_start', function(_, _) end)");
}

pub fn turnStartFiveHooks50(h: *Harness) !Result {
    return turnStartBench(
        h,
        50,
        \\jig.on('turn_start', function(_, _) end)
        \\jig.on('turn_start', function(_, _) end)
        \\jig.on('turn_start', function(_, event) event.tools.tool_0.description = 'Edited.' end)
        \\jig.on('turn_start', function(_, event) table.insert(event.prompt.jig, 'Note.') end)
        \\jig.on('turn_start', function(_, _) end)
    );
}

const TurnStartBench = struct {
    h: *Harness,
    reg: registry.Registry,
    sections: []const prompt.Section,
    offered: tools.Set,
};

fn turnStartBench(h: *Harness, count: usize, script: []const u8) !Result {
    var setup: std.heap.ArenaAllocator = .init(h.setup);
    defer setup.deinit();
    const arena = setup.allocator();

    var builder: registry.Registry.Builder = try .init(arena);
    const host = try extension.Host.create(h.setup, h.io, &builder, .{});
    defer host.destroy();

    if (script.len > 0) try host.loadSource(script, "bench.lua");
    host.freezeRegistration();

    var big_schema: std.ArrayList(u8) = .empty;
    try big_schema.appendSlice(arena, "{\"type\":\"object\",\"properties\":{");
    for (0..16) |field| {
        if (field > 0) try big_schema.append(arena, ',');
        try big_schema.print(
            arena,
            "\"field_{d}\":{{\"type\":\"string\",\"description\":\"property number {d} description\"}}",
            .{ field, field },
        );
    }
    try big_schema.appendSlice(arena, "}}");

    const names = try arena.alloc([]const u8, count);
    const defs = try arena.alloc(tools.Definition, count);
    for (0..count) |i| {
        names[i] = try arena.print("tool_{d}", .{i});
        defs[i] = .{
            .description = "A benchmark tool.",
            .parameters_json = big_schema.items,
            .prompt = &.{"Use when needed."},
        };
    }
    const offered: tools.Set = try .init(arena, names, defs);
    const lines = try arena.dupe([]const u8, &.{"You are a helpful assistant."});
    const sections = try arena.dupe(prompt.Section, &.{.{ .name = "jig", .lines = lines }});

    var ctx: TurnStartBench = .{
        .h = h,
        .reg = builder.registry(),
        .sections = sections,
        .offered = offered,
    };
    return h.measure(&ctx, turnStartRun);
}

fn turnStartRun(ctx: *TurnStartBench) !void {
    var arena: std.heap.ArenaAllocator = .init(ctx.h.allocator());
    defer arena.deinit();
    _ = ctx.reg.turnStart(arena.allocator(), .{ .sections = ctx.sections, .tools = ctx.offered }, null);
}
