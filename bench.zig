//! Runs the benchmarks, the entry point of `zig build bench`. Each one prints
//! a row: the CPU time of one iteration, then what it allocated. Benchmarks
//! are grouped in families. Each family has a short description.
//!
//! `zig build bench` runs every benchmark. `--filter text` runs the ones whose
//! name holds `text`. `--name text` runs the one whose name is `text`.
//!
//! `--json` prints each row as one line of JSON. `--once` runs each benchmark
//! once, without timing, so that Cachegrind can count its instructions (see
//! `bench/harness.zig`). `--record REV` runs each benchmark under Cachegrind
//! and prints the counts for commit REV (see `bench/record.zig`).
//!
//! `--jig PATH` also runs the program benchmarks on the `jig` executable at
//! PATH (see `bench/program.zig`). Build it with
//! `-Doptimize=safe -Dfake-model`.
//!
//! `--write-session STATE CWD MB` runs no benchmark. It writes a synthetic
//! session of about MB megabytes for the project in CWD, under the state
//! directory STATE (the value of `XDG_STATE_HOME` that jig then reads).

const std = @import("std");

const bench_harness = @import("bench/harness.zig");
const Family = bench_harness.Family;
const history = @import("bench/history.zig");
const program = @import("bench/program.zig");
const record = @import("bench/record.zig");
const replay = @import("bench/replay.zig");
const session = @import("bench/session.zig");
const workloads = @import("bench/workloads.zig");
const session_dirs = @import("src/session/dirs.zig");

const families = [_]Family{
    .{
        .name = "journal.open",
        .description = "Loads a saved session from its journal file. jig does this when it resumes a session.",
        .benchmarks = &.{
            .{ .name = "journal.open 1 MB", .run = workloads.journalOpen1 },
            .{ .name = "journal.open 8 MB", .run = workloads.journalOpen8 },
            .{ .name = "journal.open 32 MB", .run = workloads.journalOpen32 },
            .{ .name = "journal.open 32 MB compacted", .run = workloads.journalOpenCompacted32 },
        },
    },
    .{
        .name = "journal.index",
        .description = "Scans a journal file for the records on the active branch. " ++
            "jig does this before it replays a session to a UI.",
        .benchmarks = &.{.{ .name = "journal.index 8 MB", .run = workloads.journalIndex8 }},
    },
    .{
        .name = "history",
        .description = "Runs a Lua hook that reads one entry of a 32 MB session with `ctx.history`. " ++
            "The name shows whether the session was compacted and how the hook selects the entry.",
        .benchmarks = &.{
            .{ .name = "history.compacted from position", .run = history.compactedTail },
            .{ .name = "history.compacted from id", .run = history.compactedFromId },
            .{ .name = "history.compacted tool", .run = history.compactedTool },
            .{ .name = "history.uncompacted from position", .run = history.uncompactedTail },
            .{ .name = "history.uncompacted from id", .run = history.uncompactedFromId },
        },
    },
    .{
        .name = "wire",
        .description = "Encodes or decodes one protocol message between the core and a UI. " ++
            "The message is a tool result with 100 kB of text.",
        .benchmarks = &.{
            .{ .name = "wire.encode 100 kB", .run = workloads.wireEncode },
            .{ .name = "wire.decode 100 kB", .run = workloads.wireDecode },
        },
    },
    .{
        .name = "markdown.parse",
        .description = "Parses a 2000-line Markdown reply. The TUI parses each reply before it draws it.",
        .benchmarks = &.{.{ .name = "markdown.parse 2000 lines", .run = workloads.markdownParse }},
    },
    .{
        .name = "sse",
        .description = "Parses a streamed model response into text, thinking and tool calls. " ++
            "One stream uses the Chat Completions format. The other uses the Anthropic Messages format.",
        .benchmarks = &.{
            .{ .name = "sse.chat_completions 43 kB", .run = workloads.sseChatCompletions },
            .{ .name = "sse.anthropic tools 1.6 kB", .run = workloads.sseAnthropic },
        },
    },
    .{
        .name = "request.encode",
        .description = "Encodes the JSON body for one model request. " ++
            "The request has an 8 kB system prompt, 30 messages and 10 tools.",
        .benchmarks = &.{.{ .name = "request.encode 30 messages", .run = workloads.requestEncode }},
    },
    .{
        .name = "tools.definitions",
        .description = "Builds the definitions for the built-in tools. jig sends them with each model request.",
        .benchmarks = &.{.{ .name = "tools.definitions", .run = workloads.toolDefinitions }},
    },
    .{
        .name = "prompt.render",
        .description = "Renders the system prompt for one model request from its sections and tool guides.",
        .benchmarks = &.{.{ .name = "prompt.render", .run = workloads.promptRender }},
    },
    .{
        .name = "tool_result",
        .description = "Runs final hooks on a result with a nested 64 KiB presentation.",
        .benchmarks = &.{
            .{ .name = "tool_result.no_hooks", .run = workloads.resultNoHooks },
            .{ .name = "tool_result.no_op", .run = workloads.resultNoOp },
            .{ .name = "tool_result.edit", .run = workloads.resultEdit },
        },
    },
    .{
        .name = "step_start",
        .description = "Runs the Lua `step_start` hooks before a model request. " ++
            "The hooks can change the prompt and the tools. " ++
            "The name shows how many hooks and tools each benchmark has.",
        .benchmarks = &.{
            .{ .name = "step_start.no_hooks 50 tools", .run = workloads.stepStartNoHooks },
            .{ .name = "step_start.1_hook 10 tools", .run = workloads.stepStartOneHook10 },
            .{ .name = "step_start.1_hook 50 tools", .run = workloads.stepStartOneHook50 },
            .{ .name = "step_start.5_hooks 50 tools", .run = workloads.stepStartFiveHooks50 },
        },
    },
    .{
        .name = "replay.tui",
        .description = "Starts a TUI on a 40 MB session and draws its first frame. " ++
            "This includes attaching, replaying the session, and drawing the first frame.",
        .benchmarks = &.{.{ .name = "replay.tui 40 MB", .run = replay.tui40 }},
    },
    .{
        .name = "replay.pages",
        .description = "Starts a TUI on a 10 MB session and loads it one replay page at a time, " ++
            "from the latest page to the start, with the view scrolled to the top. " ++
            "It draws a frame after each page.",
        .benchmarks = &.{.{ .name = "replay.pages 10 MB", .run = replay.pages10 }},
    },
    .{
        .name = "tui.icons",
        .description = "Rasterizes TUI vector icons with z2d and measures per-frame cache lookup, " ++
            "upload check, and modal draw.",
        .benchmarks = &.{
            .{ .name = "tui.icons.rasterize copy 36x40", .run = workloads.iconRasterizeCopy },
            .{ .name = "tui.icons.rasterize maximize 36x40", .run = workloads.iconRasterizeMaximize },
            .{ .name = "tui.icons.resolve cached", .run = workloads.iconResolveCached },
            .{ .name = "tui.icons.send warm 160x48", .run = workloads.iconSendWarm },
            .{ .name = "tui.icons.info text", .run = workloads.iconFrameText },
            .{ .name = "tui.icons.info icons", .run = workloads.iconFrameIcons },
        },
    },
};

const Args = struct {
    filter: []const u8 = "",
    name: ?[]const u8 = null,
    json: bool = false,
    mode: bench_harness.Mode = .sample,
    jig: ?[]const u8 = null,
    revision: ?[]const u8 = null,
    write_session: ?struct {
        state: []const u8,
        cwd: []const u8,
        megabytes: u32,
    } = null,
};

fn parseArgs(argv: []const []const u8) !Args {
    var args: Args = .{};
    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "--filter")) {
            index += 1;
            if (index == argv.len) return error.MissingFilter;
            args.filter = argv[index];
        } else if (std.mem.eql(u8, arg, "--name")) {
            index += 1;
            if (index == argv.len) return error.MissingName;
            args.name = argv[index];
        } else if (std.mem.eql(u8, arg, "--json")) {
            args.json = true;
        } else if (std.mem.eql(u8, arg, "--once")) {
            args.mode = .once;
        } else if (std.mem.eql(u8, arg, "--jig")) {
            index += 1;
            if (index == argv.len) return error.MissingPath;
            args.jig = argv[index];
        } else if (std.mem.eql(u8, arg, "--record")) {
            index += 1;
            if (index == argv.len) return error.MissingRevision;
            args.revision = argv[index];
        } else if (std.mem.eql(u8, arg, "--write-session")) {
            if (index + 3 >= argv.len) return error.MissingArgument;
            args.write_session = .{
                .state = argv[index + 1],
                .cwd = argv[index + 2],
                .megabytes = try std.fmt.parseInt(u32, argv[index + 3], 10),
            };
            index += 3;
        } else {
            return error.UnknownArgument;
        }
    }
    return args;
}

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;

    const arena = init.arena.allocator();
    const args = try parseArgs(try init.minimal.args.toSlice(arena));

    if (args.write_session) |target| {
        const root = try std.Io.Dir.path.join(arena, &.{ target.state, "jig", "sessions" });
        var dir = try session_dirs.openDir(init.io, root, target.cwd);
        defer dir.close(init.io);
        try session.write(init.gpa, init.io, dir, @as(usize, target.megabytes) << 20, .{});
        try out.print("wrote session {s}\n", .{session.id});
        return out.flush();
    }

    if (args.revision) |rev| {
        try record.record(init.gpa, arena, init.io, out, &families, args.jig, rev);
        return out.flush();
    }

    var ran = try runFamilies(init.gpa, init.io, out, args);
    if (args.jig) |path| {
        if (try runPrograms(init.gpa, init.io, out, args, path)) ran = true;
    }

    try out.flush();
    if (args.name != null and !ran) return error.UnknownBenchmark;
}

fn runFamilies(gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, args: Args) !bool {
    var bench: bench_harness.Harness = .init(gpa, io, args.mode);
    var ran = false;
    for (&families) |*family| {
        var printed = false;
        for (family.benchmarks) |benchmark| {
            if (!selected(benchmark.name, args.filter, args.name)) continue;
            if (!args.json and !ran) try bench_harness.printHeader(out);
            if (!args.json and !printed) try bench_harness.printFamily(out, family);
            printed = true;
            const row: bench_harness.Row = .{
                .name = benchmark.name,
                .family = family,
                .result = try benchmark.run(&bench),
            };
            if (args.json) try bench_harness.printJson(out, row) else try bench_harness.printRow(out, row);
            try out.flush();
            ran = true;
        }
    }
    return ran;
}

fn runPrograms(gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, args: Args, path: []const u8) !bool {
    var ran = false;
    if (selected(program.size_name, args.filter, args.name)) {
        const bytes = try program.size(gpa, io, path);
        if (args.json) try program.printSizeJson(out, bytes) else try program.printSize(out, bytes);
        try out.flush();
        ran = true;
    }
    var header_printed = false;
    for (program.programs) |p| {
        if (!selected(p.name, args.filter, args.name)) continue;
        if (!args.json and !header_printed) {
            try program.printHeader(out);
            header_printed = true;
        }
        const result = try program.measure(gpa, io, path, p);
        if (args.json) try program.printJson(out, p, result) else try program.printRow(out, p, result);
        try out.flush();
        ran = true;
    }
    return ran;
}

test {
    _ = program;
}

fn selected(benchmark: []const u8, filter: []const u8, name: ?[]const u8) bool {
    if (filter.len > 0 and std.mem.find(u8, benchmark, filter) == null) return false;
    if (name) |wanted| return std.mem.eql(u8, benchmark, wanted);
    return true;
}
