//! The core as a child process of the UI. The UI writes requests to the
//! child's input and reads messages from its output.

const std = @import("std");

const protocol = @import("protocol.zig");
const sandbox = @import("sandbox.zig");
const remote = @import("remote.zig");
const Request = protocol.ui.Request;
const Message = protocol.core.Message;

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Child = struct {
    gpa: Allocator,
    io: Io,
    process: std.process.Child,
    stdin: ?Io.File,
    stdout: Io.File,
    stderr: Io.File,
    in: Io.File.Reader,
    out: Io.File.Writer,
    in_buffer: [4096]u8,
    out_buffer: [4096]u8,
    end: remote.UiEnd,
    ui: protocol.Sink(Message),
    ended: protocol.Sink([]const u8),
    errors: Tail,
    listening: Io.Future(void),
    reading: Io.Future(void),

    /// How long a child may take to end after its input closed.
    const patience: Io.Duration = .fromSeconds(3);

    /// Starts `argv` as a core, with the environment `environ` or else the one
    /// of this process. The messages of the core go to `ui`. When the
    /// core's output ends, `ended` gets the last lines that the core wrote to
    /// its error output; `ended` owns that text. Nothing goes to `ui` after
    /// that. `stop` frees the child.
    pub fn start(
        gpa: Allocator,
        io: Io,
        argv: []const []const u8,
        environ: ?*const std.process.Environ.Map,
        ui: protocol.Sink(Message),
        ended: protocol.Sink([]const u8),
    ) !*Child {
        const self = try gpa.create(Child);
        errdefer gpa.destroy(self);

        var process = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        // The child keeps the pipes, so that `wait` does not close a pipe
        // that a task reads.
        const stdin = process.stdin.?;
        const stdout = process.stdout.?;
        const stderr = process.stderr.?;
        process.stdin = null;
        process.stdout = null;
        process.stderr = null;

        self.* = .{
            .gpa = gpa,
            .io = io,
            .process = process,
            .stdin = stdin,
            .stdout = stdout,
            .stderr = stderr,
            .in = undefined,
            .out = undefined,
            .in_buffer = undefined,
            .out_buffer = undefined,
            .end = undefined,
            .ui = ui,
            .ended = ended,
            .errors = .{},
            .listening = undefined,
            .reading = undefined,
        };
        self.in = stdout.readerStreaming(io, &self.in_buffer);
        self.out = stdin.writerStreaming(io, &self.out_buffer);
        self.end = .{ .gpa = gpa, .io = io, .out = &self.out.interface };
        errdefer {
            stdin.close(io);
            self.process.kill(io);
            stdout.close(io);
            stderr.close(io);
        }
        self.listening = try io.concurrent(listen, .{self});
        errdefer self.listening.await(io);
        self.reading = try io.concurrent(read, .{self});
        return self;
    }

    /// Where the UI sends its requests. Use it from one task at a time, and
    /// not after `stop`.
    pub fn sink(self: *Child) protocol.Sink(Request) {
        return self.end.sink();
    }

    /// The last lines that the core wrote to its error output. Complete
    /// after `ended` got its text; call it from the task that reads that.
    pub fn lastOutput(self: *const Child) []const u8 {
        return self.errors.lastLines(8);
    }

    /// Ends the input of the core, waits until the core ended and frees the
    /// child. Kills a core that does not end.
    pub fn stop(self: *Child) void {
        const io = self.io;
        if (self.stdin) |stdin| {
            stdin.close(io);
            self.stdin = null;
        }
        self.reap();
        self.reading.await(io);
        self.stdout.close(io);
        self.stderr.close(io);
        self.end.deinit();
        self.gpa.destroy(self);
    }

    fn reap(self: *Child) void {
        const io = self.io;
        const Done = union(enum) { exited: std.process.Child.WaitError!std.process.Child.Term, late: Io.Cancelable!void };
        var buffer: [2]Done = undefined;
        var select: Io.Select(Done) = .init(io, &buffer);
        select.concurrent(.exited, std.process.Child.wait, .{ &self.process, io }) catch {
            self.process.kill(io);
            return;
        };
        select.concurrent(.late, Io.sleep, .{ io, patience, .awake }) catch {};
        const exited = if (select.await()) |first| first == .exited else |_| false;
        select.cancelDiscard();
        if (!exited) {
            self.process.kill(io);
        }
    }

    fn listen(self: *Child) void {
        self.errors.fill(self.io, self.stderr) catch {};
    }

    fn read(self: *Child) void {
        self.end.pump(&self.in.interface, self.ui) catch {};
        // A core that waits for room in its output could not end.
        _ = self.in.interface.discardRemaining() catch {};
        self.listening.await(self.io);
        const output = self.gpa.dupe(u8, self.lastOutput()) catch &.{};
        if (!self.ended.send(output)) {
            self.gpa.free(output);
        }
    }
};

/// The end of a stream of text.
const Tail = struct {
    buffer: [2 * keep]u8 = undefined,
    length: usize = 0,

    const keep = 2048;

    fn fill(tail: *Tail, io: Io, file: Io.File) Io.File.Reader.Error!void {
        while (true) {
            if (tail.length == tail.buffer.len) {
                @memmove(tail.buffer[0..keep], tail.buffer[tail.buffer.len - keep ..]);
                tail.length = keep;
            }
            const size = file.readStreaming(io, &.{tail.buffer[tail.length..]}) catch |err| switch (err) {
                error.EndOfStream => return,
                else => |e| return e,
            };
            tail.length += size;
        }
    }

    /// The last `count` lines, without the white space around them.
    fn lastLines(tail: *const Tail, count: usize) []const u8 {
        const text = std.mem.trim(u8, tail.buffer[0..tail.length], &std.ascii.whitespace);
        var start = text.len;
        for (0..count) |_| {
            start = std.mem.lastIndexOfScalar(u8, text[0..start], '\n') orelse return text;
        }
        return text[start + 1 ..];
    }
};

const testing = std.testing;
const helpers = @import("testing.zig");
const Messages = helpers.EventLog(Message);

fn tailOf(text: []const u8) Tail {
    var tail: Tail = .{};
    @memcpy(tail.buffer[0..text.len], text);
    tail.length = text.len;
    return tail;
}

test "the last lines of a tail leave out earlier lines and the white space around" {
    try testing.expectEqualStrings("", tailOf("").lastLines(2));
    try testing.expectEqualStrings("", tailOf("\n\n").lastLines(2));
    try testing.expectEqualStrings("one", tailOf("one\n").lastLines(2));
    try testing.expectEqualStrings("one\ntwo", tailOf("one\ntwo\n").lastLines(2));
    try testing.expectEqualStrings("two\nthree", tailOf("one\ntwo\nthree\n\n").lastLines(2));
    try testing.expectEqualStrings("three", tailOf("one\ntwo\nthree").lastLines(1));
}

test "a tail keeps the end of a long stream" {
    const io = testing.io;
    const pipe = try remote.TestPipe.open();
    defer pipe.read.close(io);
    var tail: Tail = .{};
    var filling = try io.concurrent(Tail.fill, .{ &tail, io, pipe.read });

    var buffer: [256]u8 = undefined;
    var writer = pipe.write.writerStreaming(io, &buffer);
    for (0..2000) |index| {
        try writer.interface.print("line {d}\n", .{index});
    }
    try writer.interface.flush();
    pipe.write.close(io);
    try filling.await(io);

    try testing.expectEqualStrings("line 1998\nline 1999", tail.lastLines(2));
}

/// Keeps the text that a child reports when its core ended.
const Ending = struct {
    happened: Io.Event = .unset,
    text: ?[]const u8 = null,

    fn deinit(self: *Ending) void {
        if (self.text) |text| testing.allocator.free(text);
    }

    fn sink(self: *Ending) protocol.Sink([]const u8) {
        return .{ .ctx = self, .sendFn = send };
    }

    fn send(ctx: *anyopaque, text: []const u8) bool {
        const self: *Ending = @ptrCast(@alignCast(ctx));
        self.text = text;
        self.happened.set(testing.io);
        return true;
    }

    fn wait(self: *Ending) ![]const u8 {
        try self.happened.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
        return self.text.?;
    }
};

/// The path of the jig that the build made.
fn builtJig() ![]const u8 {
    return testing.environ.getAlloc(testing.allocator, "JIG_EXE") catch error.SkipZigTest;
}

test "the built jig with --embed is a core that answers a prompt and ends with its input" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const exe = try builtJig();
    defer testing.allocator.free(exe);
    var messages: Messages = .{ .skip = helpers.isState };
    defer messages.deinit();
    var ending: Ending = .{};
    defer ending.deinit();

    const child = try Child.start(testing.allocator, testing.io, &.{ exe, "--embed", "--no-session", "--model", "fake" }, null, messages.sink(), ending.sink());
    var stopped = false;
    defer if (!stopped) child.stop();

    const core = child.sink();
    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
    try messages.waitFor(.response, 1);
    try testing.expectEqualStrings("fake/fake", messages.events.items[0].response.outcome.result.attach.model);

    try testing.expect(core.send(.{ .id = 1, .method = .{ .submit = try testing.allocator.dupe(u8, "ping") } }));
    try messages.waitFor(.agent_end, 1);
    try testing.expectEqualStrings("pong", try messages.text(arena_state.allocator()));

    stopped = true;
    child.stop();
    try testing.expectEqualStrings("", try ending.wait());
}

test "a core that cannot start reports why" {
    const exe = try builtJig();
    defer testing.allocator.free(exe);
    var messages: Messages = .{ .skip = helpers.isState };
    defer messages.deinit();
    var ending: Ending = .{};
    defer ending.deinit();

    const child = try Child.start(testing.allocator, testing.io, &.{ exe, "--embed", "--no-session", "--model", "nope" }, null, messages.sink(), ending.sink());
    defer child.stop();

    try testing.expect(std.mem.startsWith(u8, try ending.wait(), "unknown model"));
}

test "a new core goes on with the session file of an earlier core" {
    const sessions = @import("session.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig();
    defer testing.allocator.free(exe);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const state = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var environ = try testing.environ.createMap(arena);
    try environ.put("XDG_STATE_HOME", state);

    var id: []const u8 = "";
    for ([_][]const []const u8{
        &.{ exe, "--embed", "--model", "fake" },
        &.{ exe, "--embed", "--continue" },
    }) |argv| {
        var messages: Messages = .{ .skip = helpers.isState };
        defer messages.deinit();
        var ending: Ending = .{};
        defer ending.deinit();
        const child = try Child.start(testing.allocator, io, argv, &environ, messages.sink(), ending.sink());
        defer child.stop();

        const core = child.sink();
        try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
        try messages.waitFor(.response, 1);
        const session = messages.events.items[0].response.outcome.result.attach;
        try testing.expectEqual(sessions.id_len, session.id.len);
        // The second core has no model flag: the session names the model.
        try testing.expectEqualStrings("fake/fake", session.model);
        if (id.len > 0) {
            try testing.expectEqualStrings(id, session.id);
        }
        id = try arena.dupe(u8, session.id);

        try testing.expect(core.send(.{ .id = 1, .method = .{ .submit = try testing.allocator.dupe(u8, "ping") } }));
        try messages.waitFor(.agent_end, 1);
    }

    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buffer[0..try std.process.currentPath(io, &cwd_buffer)];
    const dir = try sessions.openDir(io, try std.fs.path.join(arena, &.{ state, "jig", "sessions" }), cwd);
    defer dir.close(io);
    const text = try dir.readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}.jsonl", .{id}), arena, .limited(1 << 20));
    const loaded = try sessions.parse(testing.allocator, text, &.{});
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(4, loaded.history.len);
    try testing.expectEqualStrings("ping", loaded.history[2].user);
    try testing.expectEqualStrings("pong", loaded.history[3].assistant.text);
}

test "the built jig restarts into a new core that goes on with the session and shows it again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig();
    defer testing.allocator.free(exe);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var environ = try testing.environ.createMap(arena);
    try environ.put("XDG_STATE_HOME", buffer[0..try tmp.dir.realPath(io, &buffer)]);

    var messages: Messages = .{ .skip = helpers.isState };
    defer messages.deinit();
    var ending: Ending = .{};
    defer ending.deinit();
    const child = try Child.start(testing.allocator, io, &.{ exe, "--embed", "--model", "fake" }, &environ, messages.sink(), ending.sink());
    defer child.stop();
    const core = child.sink();

    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
    try testing.expect(core.send(.{ .id = 1, .method = .{ .submit = try testing.allocator.dupe(u8, "ping") } }));
    try messages.waitFor(.agent_end, 1);
    const first = messages.events.items[0].response.outcome.result.attach;

    try testing.expect(core.send(.{ .id = 2, .method = .restart }));
    try messages.waitFor(.response, 3);
    messages.collect();
    const before = messages.events.items.len;
    try testing.expectEqual(protocol.core.Response{ .id = 2, .outcome = .{ .result = .restart } }, messages.events.items[before - 1].response);

    try testing.expect(core.send(.{ .id = 3, .method = .{ .attach = .{ .sink = messages.sink(), .replay = true } } }));
    try messages.waitFor(.replay_end, 1);
    const after = messages.events.items[before..];
    try testing.expectEqualStrings(first.id, after[0].response.outcome.result.attach.id);
    try testing.expectEqualStrings("fake/fake", after[0].response.outcome.result.attach.model);
    try testing.expectEqual(.replay_start, std.meta.activeTag(after[1]));
    try testing.expectEqualStrings("ping", after[2].user_message);
    try testing.expectEqualStrings("pong", after[3].text_delta);

    try testing.expect(core.send(.{ .id = 4, .method = .{ .submit = try testing.allocator.dupe(u8, "ping") } }));
    try messages.waitFor(.agent_end, 2);
}

test "the built jig tells a UI which provider cannot be used, and works with another" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try builtJig();
    defer testing.allocator.free(exe);
    var environ = try testing.environ.createMap(arena);
    _ = environ.swapRemove("CLOUDFLARE_ACCOUNT_ID");
    try environ.put("CLOUDFLARE_API_TOKEN", "t");
    var state = testing.tmpDir(.{});
    defer state.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    try environ.put("XDG_STATE_HOME", buffer[0..try state.dir.realPath(testing.io, &buffer)]);

    var messages: Messages = .{ .skip = helpers.isState };
    defer messages.deinit();
    var ending: Ending = .{};
    defer ending.deinit();
    const child = try Child.start(testing.allocator, testing.io, &.{ exe, "--embed", "--no-session", "--no-init", "--model", "fake" }, &environ, messages.sink(), ending.sink());
    defer child.stop();
    const core = child.sink();

    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
    try messages.waitFor(.notice, 2);
    try testing.expectEqualStrings("fake/fake", messages.events.items[0].response.outcome.result.attach.model);
    try testing.expectEqualStrings("the provider cloudflare-ai-gateway is not available: CLOUDFLARE_ACCOUNT_ID is not set", messages.events.items[1].notice.text);
    try testing.expectEqualStrings("the provider workers-ai is not available: CLOUDFLARE_ACCOUNT_ID is not set", messages.events.items[2].notice.text);
    try testing.expect(core.send(.{ .id = 1, .method = .{ .submit = try testing.allocator.dupe(u8, "ping") } }));
    try messages.waitFor(.agent_end, 1);
    try testing.expectEqualStrings("pong", try messages.text(arena));
}

test "a core that restarts before the first prompt keeps the model that it started with" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig();
    defer testing.allocator.free(exe);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var environ = try testing.environ.createMap(arena);
    try environ.put("XDG_STATE_HOME", buffer[0..try tmp.dir.realPath(io, &buffer)]);

    for ([_][]const []const u8{
        &.{ exe, "--embed", "--model", "fake", "--thinking", "low" },
        &.{ exe, "--embed", "--model", "fake", "--no-session" },
    }) |argv| {
        var messages: Messages = .{ .skip = helpers.isState };
        defer messages.deinit();
        var ending: Ending = .{};
        defer ending.deinit();
        const child = try Child.start(testing.allocator, io, argv, &environ, messages.sink(), ending.sink());
        defer child.stop();
        const core = child.sink();

        try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
        try testing.expect(core.send(.{ .id = 1, .method = .restart }));
        try messages.waitFor(.response, 2);
        messages.collect();
        const before = messages.events.items.len;
        try testing.expectEqual(protocol.core.Response{ .id = 1, .outcome = .{ .result = .restart } }, messages.events.items[before - 1].response);

        try testing.expect(core.send(.{ .id = 2, .method = .{ .attach = .{ .sink = messages.sink() } } }));
        try messages.waitFor(.response, 3);
        messages.collect();
        try testing.expectEqualStrings("fake/fake", messages.events.items[before].response.outcome.result.attach.model);
        try testing.expect(core.send(.{ .id = 3, .method = .{ .submit = try testing.allocator.dupe(u8, "ping") } }));
        try messages.waitFor(.agent_end, 1);
    }
}

test "the built jig runs init.lua: its defaults, its notices and its hooks work, and --no-init skips it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig();
    defer testing.allocator.free(exe);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "jig/lua");
    try tmp.dir.writeFile(io, .{ .sub_path = "jig/lua/words.lua", .data = "return { ended = 'the run ended' }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "jig/init.lua", .data =
        \\local words = require("words")
        \\jig.model = "fake"
        \\jig.providers["local"] = { url = "http://127.0.0.1:9/v1", models = { small = {} } }
        \\jig.notify("loaded")
        \\jig.on("run_end", function() jig.notify(words.ended); jig.model = "local/small" end)
        \\jig.on("tool_call", function(call) return "no " .. call.name end)
        \\error("the rest is skipped")
    });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var environ = try testing.environ.createMap(arena);
    try environ.put("XDG_CONFIG_HOME", buffer[0..try tmp.dir.realPath(io, &buffer)]);
    try environ.put("CLOUDFLARE_ACCOUNT_ID", "a");
    try environ.put("CLOUDFLARE_API_TOKEN", "t");

    {
        var messages: Messages = .{ .skip = helpers.isState };
        defer messages.deinit();
        var ending: Ending = .{};
        defer ending.deinit();
        const child = try Child.start(testing.allocator, io, &.{ exe, "--embed", "--no-session" }, &environ, messages.sink(), ending.sink());
        defer child.stop();
        const core = child.sink();

        try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
        try messages.waitFor(.notice, 2);
        try testing.expectEqualStrings("fake/fake", messages.events.items[0].response.outcome.result.attach.model);
        try testing.expectEqualStrings("loaded", messages.events.items[1].notice.text);
        try testing.expectEqual(.info, messages.events.items[1].notice.kind);
        try testing.expectEqualStrings("init.lua:7: the rest is skipped", messages.events.items[2].notice.text);

        try testing.expect(core.send(.{ .id = 1, .method = .{ .submit = try testing.allocator.dupe(u8, "tools") } }));
        try messages.waitFor(.agent_end, 1);
        messages.collect();
        // The hook blocks every call, so the script of the fake model writes no file here.
        var blocked: usize = 0;
        var ended = false;
        for (messages.events.items) |event| switch (event) {
            .tool_result => |result| {
                try testing.expect(result.is_error);
                blocked += 1;
            },
            .notice => |notice| ended = ended or std.mem.eql(u8, notice.text, "the run ended"),
            else => {},
        };
        try testing.expect(blocked >= 1);
        try testing.expect(ended);

        // The hook selected a model, as a UI does.
        try messages.waitFor(.selection, 1);
        messages.collect();
        const selected = for (messages.events.items) |event| switch (event) {
            .selection => |selection| break selection,
            else => {},
        } else unreachable;
        try testing.expectEqualStrings("local/small", selected.model);
    }

    var messages: Messages = .{ .skip = helpers.isState };
    defer messages.deinit();
    var ending: Ending = .{};
    defer ending.deinit();
    const child = try Child.start(testing.allocator, io, &.{ exe, "--embed", "--no-session", "--no-init", "--model", "fake" }, &environ, messages.sink(), ending.sink());
    defer child.stop();
    try testing.expect(child.sink().send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
    try testing.expect(child.sink().send(.{ .id = 1, .method = .{ .submit = try testing.allocator.dupe(u8, "ping") } }));
    try messages.waitFor(.agent_end, 1);
    try testing.expectEqual(0, messages.count(.notice));
}

/// Waits for a footer with `rows` rows and returns it. The log owns it.
fn waitForFooter(messages: *Messages, rows: usize) !protocol.core.Widget {
    var seen: usize = 0;
    while (true) {
        try messages.waitFor(.widget, seen + 1);
        seen = messages.count(.widget);
        var index = messages.events.items.len;
        while (index > 0) : (index -= 1) switch (messages.events.items[index - 1]) {
            // The newest footer counts, and the other widgets come between.
            .widget => |widget| if (std.mem.eql(u8, widget.name, "footer")) {
                if (widget.rows.len == rows) return widget;
                break;
            },
            else => {},
        };
    }
}

test "the built jig sends its footer to a UI, and a jig.ui.footer of init.lua adds to it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig();
    defer testing.allocator.free(exe);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "jig");
    try tmp.dir.writeFile(io, .{ .sub_path = "jig/init.lua", .data =
        \\jig.model = "fake"
        \\local default = jig.ui.footer
        \\function jig.ui.footer(ctx)
        \\  local rows = default(ctx)
        \\  rows[3] = { "mine", ctx.model .. " " .. (jig.usage().output == ctx.usage.output and "same" or "other") }
        \\  return rows
        \\end
    });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var environ = try testing.environ.createMap(arena);
    try environ.put("XDG_CONFIG_HOME", buffer[0..try tmp.dir.realPath(io, &buffer)]);

    for ([_]struct { []const []const u8, usize }{
        .{ &.{ exe, "--embed", "--no-session", "--no-init", "--model", "fake" }, 2 },
        .{ &.{ exe, "--embed", "--no-session" }, 3 },
    }) |case| {
        var messages: Messages = .{};
        defer messages.deinit();
        var ending: Ending = .{};
        defer ending.deinit();
        const child = try Child.start(testing.allocator, io, case[0], &environ, messages.sink(), ending.sink());
        defer child.stop();
        try testing.expect(child.sink().send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
        const footer = try waitForFooter(&messages, case[1]);
        try testing.expect(std.mem.startsWith(u8, footer.rows[0][0].text, "/"));
        try testing.expectEqualStrings("fake/fake", footer.rows[1][1].text);
        if (case[1] == 3) {
            try testing.expectEqualStrings("mine", footer.rows[2][0].text);
            try testing.expectEqualStrings("fake/fake same", footer.rows[2][1].text);
        }
    }
}

test "the built jig gives a command its own rules through a shim, denies one with a reason, and leaves the rest to the base" {
    if (!sandbox.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig();
    defer testing.allocator.free(exe);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "jig");
    try tmp.dir.createDirPath(io, "work/guarded");
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, buffer[0..try tmp.dir.realPath(io, &buffer)]);
    const work = try std.fs.path.join(arena, &.{ root, "work" });
    try tmp.dir.writeFile(io, .{ .sub_path = "jig/init.lua", .data = try std.fmt.allocPrint(arena,
        \\jig.model = "fake"
        \\jig.sandbox = {{
        \\  write = {{ allow = {{ "{0s}" }}, deny = {{ "{0s}/guarded" }} }},
        \\  commands = {{
        \\    touch = {{ write = {{ allow = {{ "{0s}/guarded" }} }} }},
        \\    mkdir = {{ "deny", {{ reason = "use the write tool" }} }},
        \\  }},
        \\}}
    , .{work}) });
    var environ = try testing.environ.createMap(arena);
    try environ.put("XDG_CONFIG_HOME", root);

    var messages: Messages = .{ .skip = helpers.isState };
    defer messages.deinit();
    var ending: Ending = .{};
    defer ending.deinit();
    const child = try Child.start(testing.allocator, io, &.{ exe, "--embed", "--no-session" }, &environ, messages.sink(), ending.sink());
    defer child.stop();
    const core = child.sink();
    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
    const script = try std.fmt.allocPrint(arena,
        \\$ touch {0s}/guarded/a; echo touch=$?; mkdir {0s}/new; echo mkdir=$?; printf x | tee {0s}/guarded/b > /dev/null; echo tee=$?; echo '{{"id":1,"method":"pick_model"}}' | nc -U "$(dirname "$(dirname "$(command -v touch)")")/core.sock"; echo nc=$?
    , .{work});
    try testing.expect(core.send(.{ .id = 1, .method = .{ .submit = try testing.allocator.dupe(u8, script) } }));
    try messages.waitFor(.agent_end, 1);
    messages.collect();

    const output = for (messages.events.items) |event| switch (event) {
        .tool_result => |result| break result.expanded.text,
        else => {},
    } else return error.TestUnexpectedResult;
    errdefer std.debug.print("the command printed:\n{s}\n", .{output});
    try testing.expect(std.mem.indexOf(u8, output, "touch=0") != null);
    try tmp.dir.access(io, "work/guarded/a", .{});
    try testing.expect(std.mem.indexOf(u8, output, "jig: use the write tool") != null);
    try testing.expect(std.mem.indexOf(u8, output, "mkdir=1") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "work/new", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "work/guarded/b", .{}));
    try testing.expect(std.mem.indexOf(u8, output, "tee=1") != null);
    // The socket of the core is next to the shims, and no sandboxed process reaches it.
    try testing.expect(std.mem.indexOf(u8, output, "nc=0") == null);
    try testing.expect(std.mem.indexOf(u8, output, "nc=1") != null);
}

test "the built jig holds the tools to the sandbox policy of init.lua and tells the model about it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig();
    defer testing.allocator.free(exe);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "jig");
    try tmp.dir.writeFile(io, .{ .sub_path = "jig/init.lua", .data =
        \\jig.model = "fake"
        \\jig.sandbox = { write = { deny = { ".", "" } } }
        \\jig.on("before_request", function(prompt)
        \\  if prompt.system:find("- Writes are not allowed below: ", 1, true) then jig.notify("the prompt has the policy") end
        \\end)
    });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var environ = try testing.environ.createMap(arena);
    try environ.put("XDG_CONFIG_HOME", buffer[0..try tmp.dir.realPath(io, &buffer)]);
    try environ.put("CLOUDFLARE_ACCOUNT_ID", "a");
    try environ.put("CLOUDFLARE_API_TOKEN", "t");

    var messages: Messages = .{ .skip = helpers.isState };
    defer messages.deinit();
    var ending: Ending = .{};
    defer ending.deinit();
    const child = try Child.start(testing.allocator, io, &.{ exe, "--embed", "--no-session" }, &environ, messages.sink(), ending.sink());
    defer child.stop();
    const core = child.sink();

    try testing.expect(core.send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
    try testing.expect(core.send(.{ .id = 1, .method = .{ .submit = try testing.allocator.dupe(u8, "tools") } }));
    try messages.waitFor(.agent_end, 1);
    messages.collect();

    var refused: usize = 0;
    var told = false;
    var problem = false;
    for (messages.events.items) |event| switch (event) {
        .tool_result => |result| if (std.mem.endsWith(u8, result.expanded.text, "fake.txt: the sandbox does not allow a write here")) {
            try testing.expect(result.is_error);
            refused += 1;
        },
        .notice => |notice| {
            told = told or std.mem.eql(u8, notice.text, "the prompt has the policy");
            problem = problem or std.mem.eql(u8, notice.text, "the sandbox pattern  is not used: it is empty");
        },
        else => {},
    };
    // The write and the edit of the script.
    try testing.expectEqual(2, refused);
    try testing.expect(told);
    try testing.expect(problem);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, "fake.txt", .{}));
}

test "jig named jig-sandbox runs a program in the sandbox of the profile on fd 3" {
    if (!@import("sandbox.zig").supported) {
        return error.SkipZigTest;
    }
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try builtJig();
    defer testing.allocator.free(exe);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const blocked = try std.fs.path.join(arena, &.{ root, "blocked" });
    const jig = try std.Io.Dir.cwd().realPathFileAlloc(io, exe, arena);
    const profile = "(version 1)(allow default)(deny file-write*)(allow file-write* (literal \"/dev/null\"))";

    const script = try std.fmt.allocPrint(arena, "exec 3>&- ; printf '%s' '{s}' > profile; exec 3<profile; exec -a jig-sandbox {s} /bin/sh -c 'touch {s} 2>&1; echo \"fd3: $(ls /dev/fd/3 2>&1 | head -c 2)\"'", .{ profile, jig, blocked });
    const sandboxed = try std.process.run(arena, io, .{ .argv = &.{ "/bin/bash", "-c", script }, .cwd = .{ .path = root } });
    errdefer std.debug.print("{s}{s}\n", .{ sandboxed.stdout, sandboxed.stderr });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, sandboxed.term);
    try testing.expect(std.mem.indexOf(u8, sandboxed.stdout, "Operation not permitted") != null);
    // The program does not get the profile's descriptor.
    try testing.expect(std.mem.indexOf(u8, sandboxed.stdout, "fd3: ls") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "blocked", .{}));

    const bad = try std.process.run(arena, io, .{ .argv = &.{ "/bin/bash", "-c", try std.fmt.allocPrint(arena, "exec -a jig-sandbox {s} /bin/true 3</dev/null", .{jig}) } });
    try testing.expectEqual(std.process.Child.Term{ .exited = 126 }, bad.term);
    try testing.expect(std.mem.startsWith(u8, bad.stderr, "jig: cannot apply the sandbox"));
}

test "zig build installs the Lua type definitions below the prefix of jig" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try builtJig();
    defer testing.allocator.free(exe);
    const prefix = std.fs.path.dirname(std.fs.path.dirname(exe).?) orelse ".";
    const path = try std.fs.path.join(arena, &.{ prefix, "share", "jig", "types", "jig.lua" });
    const installed = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
    try testing.expectEqualStrings(@import("extension.zig").types, installed);
}

test "the built jig has no sandbox unless init.lua turns it on, and its prompt holds the guidelines and sections" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig();
    defer testing.allocator.free(exe);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "jig");
    try tmp.dir.writeFile(io, .{ .sub_path = "jig/init.lua", .data =
        \\jig.model = "fake"
        \\table.insert(jig.prompt, "Rules of the project.")
        \\jig.on("before_request", function(prompt)
        \\  jig.notify(prompt.system:find("sandbox", 1, true) and "sandbox" or "none")
        \\  local parts = { "\n# Tools\n", "\n## bash\n", "Rules of the project.", "\nWorking directory: " }
        \\  local last = 0
        \\  for _, part in ipairs(parts) do
        \\    local at = prompt.system:find(part, 1, true)
        \\    if not at or at < last then jig.notify("missing or out of order: " .. part) end
        \\    last = at or last
        \\  end
        \\end)
    });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var environ = try testing.environ.createMap(arena);
    try environ.put("XDG_CONFIG_HOME", buffer[0..try tmp.dir.realPath(io, &buffer)]);
    try environ.put("CLOUDFLARE_ACCOUNT_ID", "a");
    try environ.put("CLOUDFLARE_API_TOKEN", "t");

    var messages: Messages = .{ .skip = helpers.isState };
    defer messages.deinit();
    var ending: Ending = .{};
    defer ending.deinit();
    const child = try Child.start(testing.allocator, io, &.{ exe, "--embed", "--no-session" }, &environ, messages.sink(), ending.sink());
    defer child.stop();
    try testing.expect(child.sink().send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
    try testing.expect(child.sink().send(.{ .id = 1, .method = .{ .submit = try testing.allocator.dupe(u8, "ping") } }));
    try messages.waitFor(.agent_end, 1);
    messages.collect();

    var told: ?[]const u8 = null;
    for (messages.events.items) |event| switch (event) {
        .notice => |notice| {
            if (std.mem.eql(u8, notice.text, "sandbox") or std.mem.eql(u8, notice.text, "none")) told = notice.text;
            try testing.expect(!std.mem.startsWith(u8, notice.text, "missing or out of order"));
            try testing.expect(std.mem.indexOf(u8, notice.text, "no sandbox for commands") == null);
        },
        else => {},
    };
    try testing.expectEqualStrings("none", told.?);
}

test "the built jig names its installed docs in the prompt and in jig.paths.docs, and jig docs searches them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig();
    defer testing.allocator.free(exe);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try std.Io.Dir.cwd().realPathFile(io, "zig-out/share/jig/doc", &buffer)];

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "jig");
    try tmp.dir.writeFile(io, .{ .sub_path = "jig/init.lua", .data =
        \\jig.model = "fake"
        \\jig.on("before_request", function(prompt)
        \\  local section = jig.paths.docs .. ": start with index.md"
        \\  jig.notify(prompt.system:find(section, 1, true) and "docs" or "no docs")
        \\end)
    });
    var config_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var environ = try testing.environ.createMap(arena);
    try environ.put("XDG_CONFIG_HOME", config_buffer[0..try tmp.dir.realPath(io, &config_buffer)]);

    var messages: Messages = .{ .skip = helpers.isState };
    defer messages.deinit();
    var ending: Ending = .{};
    defer ending.deinit();
    const child = try Child.start(testing.allocator, io, &.{ exe, "--embed", "--no-session" }, &environ, messages.sink(), ending.sink());
    defer child.stop();
    try testing.expect(child.sink().send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
    try testing.expect(child.sink().send(.{ .id = 1, .method = .{ .submit = try testing.allocator.dupe(u8, "ping") } }));
    try messages.waitFor(.agent_end, 1);
    messages.collect();
    var told: ?[]const u8 = null;
    for (messages.events.items) |event| switch (event) {
        .notice => |notice| if (std.mem.endsWith(u8, notice.text, "docs")) {
            told = notice.text;
        },
        else => {},
    };
    try testing.expectEqualStrings("docs", told.?);

    const run = try std.process.run(arena, io, .{ .argv = &.{ exe, "docs" } });
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}\n", .{root}), run.stdout);
    const found = try std.process.run(arena, io, .{ .argv = &.{ exe, "docs", "jig docs" } });
    try testing.expect(std.mem.indexOf(u8, found.stdout, "index.md:") != null);
}

test "the built jig puts the context files and the skills in the prompt, and tells the user of a skill in two places" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const exe = try builtJig();
    defer testing.allocator.free(exe);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const files = [_][2][]const u8{
        .{ "config/jig/AGENTS.md", "GLOBAL RULES" },
        .{ "config/jig/NOTES.md", "GLOBAL NOTES" },
        .{ "config/jig/skills/demo/SKILL.md", "---\nname: demo\ndescription: The config one.\n---\n" },
        .{ "data/jig/skills/demo/SKILL.md", "---\nname: demo\ndescription: The data one.\n---\n" },
        .{
            "config/jig/init.lua",
            \\jig.model = "fake"
            \\table.insert(jig.context, "NOTES.md")
            \\jig.on("before_request", function(prompt)
            \\  for _, part in ipairs({ "GLOBAL RULES", "GLOBAL NOTES", "- demo (", "The data one." }) do
            \\    if not prompt.system:find(part, 1, true) then jig.notify("missing: " .. part) end
            \\  end
            \\  if prompt.system:find("The config one.", 1, true) then jig.notify("both skills") end
            \\end)
        },
    };
    for (files) |file| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(file[0]).?);
        try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var environ = try testing.environ.createMap(arena);
    try environ.put("XDG_CONFIG_HOME", try std.fs.path.join(arena, &.{ root, "config" }));
    try environ.put("XDG_DATA_HOME", try std.fs.path.join(arena, &.{ root, "data" }));
    try environ.put("CLOUDFLARE_ACCOUNT_ID", "a");
    try environ.put("CLOUDFLARE_API_TOKEN", "t");

    var messages: Messages = .{ .skip = helpers.isState };
    defer messages.deinit();
    var ending: Ending = .{};
    defer ending.deinit();
    const child = try Child.start(testing.allocator, io, &.{ exe, "--embed", "--no-session" }, &environ, messages.sink(), ending.sink());
    defer child.stop();
    try testing.expect(child.sink().send(.{ .id = 0, .method = .{ .attach = .{ .sink = messages.sink() } } }));
    try testing.expect(child.sink().send(.{ .id = 1, .method = .{ .submit = try testing.allocator.dupe(u8, "ping") } }));
    try messages.waitFor(.agent_end, 1);
    messages.collect();

    var duplicate = false;
    for (messages.events.items) |event| switch (event) {
        .notice => |notice| {
            errdefer std.debug.print("{s}\n", .{notice.text});
            try testing.expect(!std.mem.startsWith(u8, notice.text, "missing: "));
            try testing.expect(!std.mem.eql(u8, notice.text, "both skills"));
            if (std.mem.startsWith(u8, notice.text, "the skill demo is in more than one place; using ")) {
                duplicate = true;
                try testing.expect(std.mem.indexOf(u8, notice.text, "/data/jig/skills/demo/SKILL.md, not ") != null);
            }
        },
        else => {},
    };
    try testing.expect(duplicate);
}
