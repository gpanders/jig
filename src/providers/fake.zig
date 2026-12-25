//! A scripted provider for offline UI and loop work.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const helpers = @import("../testing.zig");
const Recorder = @import("http.zig").Recorder;
const models = @import("models.zig");
const provider = @import("provider.zig");

/// Whether jig offers the fake model. The `fake-model` build option sets it.
pub const enabled = builtin.is_test or build_options.fake_model;

/// The picture that the `image` script writes.
const png = @embedFile("fake.png");

pub const Fake = struct {
    io: std.Io,
    gpa: std.mem.Allocator = std.heap.smp_allocator,
    /// The directory the tool calls work in.
    cwd: []const u8 = ".",
    /// Delay between characters for the `slow` script.
    slow_delay: std.Io.Duration = .fromSeconds(1),
    /// Fixed text returned by `transcribe`. Null formats media type and byte count.
    transcript: ?[]const u8 = null,

    pub fn asProvider(self: *Fake) provider.Provider {
        return .{
            .ctx = self,
            .streamFn = stream,
            .transcribeFn = transcribe,
            .openTranscriptionStreamFn = openTranscriptionStream,
        };
    }

    const FakeStream = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        abort: *Latch,
        transcript: ?[]const u8,
        state: Locked(QueueState) = .init(.{}),
        ready: std.Io.Event = .unset,

        const Queued = union(enum) {
            interim: []u8,
            final: []u8,
            done,
        };

        const QueueState = struct {
            events: std.ArrayList(Queued) = .empty,
            head: usize = 0,
            chunks: usize = 0,
            finished: bool = false,
        };

        const default_words = [_][]const u8{ "hello", "world", "from", "fake", "stream" };

        fn create(
            gpa: std.mem.Allocator,
            io: std.Io,
            transcript: ?[]const u8,
            abort: *Latch,
        ) std.mem.Allocator.Error!*FakeStream {
            const self = try gpa.create(FakeStream);
            self.* = .{
                .gpa = gpa,
                .io = io,
                .abort = abort,
                .transcript = transcript,
            };
            return self;
        }

        fn asStream(self: *FakeStream) provider.TranscriptionStream {
            return .{
                .ctx = self,
                .sendAudioFn = sendAudio,
                .finishFn = finish,
                .nextEventFn = nextEvent,
                .deinitFn = closeStream,
            };
        }

        fn buildProgressive(self: *FakeStream, count: usize) std.mem.Allocator.Error![]u8 {
            if (self.transcript) |fixed| {
                var words: std.ArrayList([]const u8) = .empty;
                defer words.deinit(self.gpa);
                var it = std.mem.tokenizeAny(u8, fixed, " \t\r\n");
                while (it.next()) |w| try words.append(self.gpa, w);
                if (words.items.len == 0) return self.gpa.dupe(u8, fixed);
                const take = @min(count, words.items.len);
                return std.mem.join(self.gpa, " ", words.items[0..take]);
            }
            const take = @min(count, default_words.len);
            return std.mem.join(self.gpa, " ", default_words[0..take]);
        }

        fn sendAudio(ctx: *anyopaque, pcm16: []const u8) provider.StreamError!void {
            const self: *FakeStream = @ptrCast(@alignCast(ctx));
            if (self.abort.isSet()) return error.Aborted;
            if (pcm16.len == 0) return;
            const guard = self.state.lockCancelable(self.io) catch return error.Aborted;
            defer guard.unlock(self.io);
            if (guard.value.finished) return;
            guard.value.chunks += 1;
            const text = try self.buildProgressive(guard.value.chunks);
            errdefer self.gpa.free(text);
            try guard.value.events.append(self.gpa, .{ .interim = text });
            self.ready.set(self.io);
        }

        fn finish(ctx: *anyopaque) provider.StreamError!void {
            const self: *FakeStream = @ptrCast(@alignCast(ctx));
            if (self.abort.isSet()) return error.Aborted;
            const guard = self.state.lockCancelable(self.io) catch return error.Aborted;
            defer guard.unlock(self.io);
            if (guard.value.finished) return;
            guard.value.finished = true;
            if (guard.value.chunks > 0) {
                const full = if (self.transcript) |fixed|
                    try self.gpa.dupe(u8, fixed)
                else
                    try std.mem.join(self.gpa, " ", &default_words);
                errdefer self.gpa.free(full);
                try guard.value.events.append(self.gpa, .{ .final = full });
            }
            try guard.value.events.append(self.gpa, .done);
            self.ready.set(self.io);
        }

        fn nextEvent(ctx: *anyopaque, arena: std.mem.Allocator) provider.StreamError!provider.TranscriptEvent {
            const self: *FakeStream = @ptrCast(@alignCast(ctx));
            while (true) {
                if (self.abort.isSet()) return error.Aborted;
                const popped: ?Queued = blk: {
                    const guard = self.state.lockCancelable(self.io) catch return error.Aborted;
                    defer guard.unlock(self.io);
                    if (guard.value.head < guard.value.events.items.len) {
                        const item = guard.value.events.items[guard.value.head];
                        guard.value.head += 1;
                        if (guard.value.head == guard.value.events.items.len) {
                            guard.value.events.clearRetainingCapacity();
                            guard.value.head = 0;
                            self.ready.reset();
                        }
                        break :blk item;
                    }
                    self.ready.reset();
                    break :blk null;
                };
                if (popped) |ev| {
                    switch (ev) {
                        .interim => |text| {
                            defer self.gpa.free(text);
                            return .{ .interim = try arena.dupe(u8, text) };
                        },
                        .final => |text| {
                            defer self.gpa.free(text);
                            return .{ .final = try arena.dupe(u8, text) };
                        },
                        .done => return .done,
                    }
                }
                const Wait = union(enum) {
                    ready: std.Io.Cancelable!void,
                    stop: bool,
                };
                var buf: [2]Wait = undefined;
                var select: std.Io.Select(Wait) = .init(self.io, &buf);
                defer select.cancelDiscard();
                select.concurrent(.ready, std.Io.Event.wait, .{ &self.ready, self.io }) catch return error.Aborted;
                select.concurrent(.stop, Latch.wait, .{ self.abort, self.io, .none }) catch return error.Aborted;
                switch (select.await() catch return error.Aborted) {
                    .ready => |res| res catch return error.Aborted,
                    .stop => |set| if (set) return error.Aborted,
                }
            }
        }

        fn closeStream(ctx: *anyopaque) void {
            const self: *FakeStream = @ptrCast(@alignCast(ctx));
            const s = &self.state.inner;
            for (s.events.items[s.head..]) |ev| switch (ev) {
                .interim, .final => |text| self.gpa.free(text),
                .done => {},
            };
            s.events.deinit(self.gpa);
            const gpa = self.gpa;
            self.* = undefined;
            gpa.destroy(self);
        }
    };

    fn openTranscriptionStream(
        ctx: *anyopaque,
        request: provider.TranscriptionStreamRequest,
        abort: *Latch,
        diagnostics: *provider.Diagnostics,
    ) provider.StreamError!provider.TranscriptionStream {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        if (abort.isSet()) return error.Aborted;
        if (!request.model.shape.streamsTranscription()) {
            return diagnostics.fail("the model {s} does not support streaming transcription", .{request.model.name});
        }
        const stream_obj = try FakeStream.create(self.gpa, self.io, self.transcript, abort);
        return stream_obj.asStream();
    }

    fn transcribe(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        request: provider.TranscribeApiRequest,
        abort: *Latch,
        diagnostics: *provider.Diagnostics,
    ) provider.StreamError![]const u8 {
        _ = diagnostics;
        const self: *Fake = @ptrCast(@alignCast(ctx));
        if (abort.isSet()) return error.Aborted;
        if (self.transcript) |fixed| return arena.dupe(u8, fixed);
        const semi = std.mem.findScalar(u8, request.media_type, ';') orelse request.media_type.len;
        const base = std.mem.trim(u8, request.media_type[0..semi], " \t");
        return arena.print("transcribed {s} ({d} bytes)", .{ base, request.data.len });
    }

    fn stream(
        ctx: *anyopaque,
        request: provider.Request,
        out: provider.StreamSink,
        abort: *Latch,
        diagnostics: *provider.Diagnostics,
    ) provider.StreamError!provider.Finish {
        _ = diagnostics;
        const self: *Fake = @ptrCast(@alignCast(ctx));
        if (request.messages.len > 0) switch (request.messages[request.messages.len - 1]) {
            .tool_result => return replyText(out, "done"),
            .post => |post| if (isNotice(post)) return replyText(out, "done"),
            else => {},
        };
        const prompt = lastParagraph(lastUser(request.messages));

        if (std.mem.eql(u8, prompt, "ping")) {
            return replyText(out, "pong");
        }
        if (std.mem.eql(u8, prompt, "tools")) {
            return self.toolTour(out);
        }
        if (std.mem.eql(u8, prompt, "sleep")) {
            return self.sleepCall(out);
        }
        if (std.mem.eql(u8, prompt, "slow")) {
            return self.slow(out, abort);
        }
        if (std.mem.eql(u8, prompt, "image")) {
            return self.image(out);
        }
        if (std.mem.eql(u8, prompt, "display")) {
            return displayCall(out);
        }
        if (std.mem.eql(u8, prompt, "question")) {
            return questionCall(out);
        }
        if (std.mem.eql(u8, prompt, "agent")) {
            return startAgent(out);
        }
        if (std.mem.startsWith(u8, prompt, "agents ")) {
            return startAgents(out, prompt["agents ".len..]);
        }
        if (std.mem.startsWith(u8, prompt, "stream ")) {
            const count = std.fmt.parseInt(u32, prompt["stream ".len..], 10) catch return error.Provider;
            for (0..count) |_| out.textDelta("word ");
            return .stop;
        }
        if (std.mem.startsWith(u8, prompt, "$ ")) {
            return self.command(out, prompt["$ ".len..]);
        }
        if (std.mem.startsWith(u8, prompt, "lua ")) {
            return luaCall(out, prompt["lua ".len..]);
        }
        if (std.mem.startsWith(u8, prompt, "message ")) {
            return sendMessage(out, prompt["message ".len..]);
        }
        if (std.mem.startsWith(u8, prompt, "wait ")) {
            return waitJob(out, prompt["wait ".len..]);
        }

        out.textDelta(prompt);
        return .stop;
    }

    /// Writes two files and prints two lines in `cwd`.
    fn toolTour(self: *Fake, out: provider.StreamSink) provider.StreamError!provider.Finish {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&path_buffer, "{s}/fake.txt", .{self.cwd}) catch return error.Provider;
        var other_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const other = std.mem.print(&other_buffer, "{s}/other.txt", .{self.cwd}) catch return error.Provider;
        // The sink copies each call, so the arguments can live on the stack.
        var buffers: [4][std.fs.max_path_bytes + 256]u8 = undefined;
        const calls = [_]struct { []const u8, []const u8, []const u8 }{
            .{
                "call-write",
                "write",
                std.mem.print(
                    &buffers[0],
                    "{f}",
                    .{std.json.fmt(.{ .path = path, .content = "ho" }, .{})},
                ) catch return error.Provider,
            },
            .{
                "call-write-other",
                "write",
                std.mem.print(
                    &buffers[1],
                    "{f}",
                    .{std.json.fmt(.{ .path = other, .content = "hi" }, .{})},
                ) catch return error.Provider,
            },
            .{
                "call-bash-one",
                "bash",
                std.mem.print(
                    &buffers[2],
                    "{f}",
                    .{std.json.fmt(.{ .command = "echo hi", .timeout = 10, .cwd = self.cwd }, .{})},
                ) catch return error.Provider,
            },
            .{
                "call-bash-two",
                "bash",
                std.mem.print(
                    &buffers[3],
                    "{f}",
                    .{std.json.fmt(.{ .command = "echo ho", .timeout = 10, .cwd = self.cwd }, .{})},
                ) catch return error.Provider,
            },
        };
        out.textDelta("running the tools");
        for (calls) |call| out.toolCall(.{ .id = call[0], .name = call[1], .args_json = call[2] });
        return .tool_calls;
    }

    fn slow(self: *Fake, out: provider.StreamSink, abort: *Latch) provider.StreamError!provider.Finish {
        var index: usize = 0;
        while (index < 60) : (index += 1) {
            out.textDelta(".");
            // The wait ends at once when the abort signal is set.
            if (abort.wait(self.io, .{ .duration = .{ .raw = self.slow_delay, .clock = .awake } })) {
                return error.Aborted;
            }
        }
        return .stop;
    }

    /// Writes `fake.png` in `cwd` and reads it.
    fn image(self: *Fake, out: provider.StreamSink) provider.StreamError!provider.Finish {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&path_buffer, "{s}/fake.png", .{self.cwd}) catch return error.Provider;
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = png }) catch return error.Provider;
        var buffer: [std.fs.max_path_bytes + 32]u8 = undefined;
        const args = std.mem.print(&buffer, "{f}", .{std.json.fmt(.{ .path = path }, .{})}) catch return error.Provider;
        out.textDelta("reading an image");
        out.toolCall(.{ .id = "call-image", .name = "read", .args_json = args });
        return .tool_calls;
    }

    fn startAgent(out: provider.StreamSink) provider.Finish {
        out.textDelta("starting a child agent");
        out.toolCall(.{
            .id = "call-agent",
            .name = "agent__spawn",
            .args_json = "{\"title\":\"Count slowly\",\"prompt\":\"slow\"}",
        });
        return .tool_calls;
    }

    /// Starts as many child agents as the first word of `script` specifies,
    /// each with the rest as its prompt.
    fn startAgents(out: provider.StreamSink, script: []const u8) provider.StreamError!provider.Finish {
        const count_text, const prompt = std.mem.cutScalar(u8, script, ' ') orelse return error.Provider;
        const count = std.fmt.parseInt(u8, count_text, 10) catch return error.Provider;
        var args_buffer: [1024]u8 = undefined;
        const args = std.mem.print(&args_buffer, "{f}", .{
            std.json.fmt(.{ .title = "Child", .prompt = prompt }, .{}),
        }) catch return error.Provider;
        for (0..count) |index| {
            var id_buffer: [32]u8 = undefined;
            const id = std.mem.print(&id_buffer, "call-agent-{d}", .{index}) catch return error.Provider;
            out.toolCall(.{ .id = id, .name = "agent__spawn", .args_json = args });
        }
        return .tool_calls;
    }

    fn sendMessage(out: provider.StreamSink, script: []const u8) provider.StreamError!provider.Finish {
        const space = std.mem.findScalar(u8, script, ' ') orelse script.len;
        const text = if (space < script.len) script[space + 1 ..] else "";
        var buffer: [4096]u8 = undefined;
        const args = std.mem.print(
            &buffer,
            "{{\"to\":[{s}],\"text\":{f}}}",
            .{ script[0..space], std.json.fmt(text, .{}) },
        ) catch return error.Provider;
        out.toolCall(.{ .id = "call-message", .name = "agent__message", .args_json = args });
        return .tool_calls;
    }

    /// Waits on the job whose number is `script`.
    fn waitJob(out: provider.StreamSink, script: []const u8) provider.StreamError!provider.Finish {
        const id = std.fmt.parseInt(u32, script, 10) catch return replyText(out, "wait needs a job number");
        var buffer: [64]u8 = undefined;
        const args = std.mem.print(&buffer, "{{\"id\":{d},\"timeout\":120}}", .{id}) catch return error.Provider;
        out.toolCall(.{ .id = "call-wait", .name = "job__wait", .args_json = args });
        return .tool_calls;
    }

    fn isNotice(post: provider.Posted) bool {
        return post.name.len > 0 and std.mem.findScalar(u8, post.name, '.') == null;
    }

    fn lastParagraph(prompt: []const u8) []const u8 {
        const end = std.mem.findLast(u8, prompt, "\n\n") orelse return prompt;
        return prompt[end + 2 ..];
    }

    fn replyText(out: provider.StreamSink, text: []const u8) provider.Finish {
        out.textDelta(text);
        return .stop;
    }

    fn displayCall(out: provider.StreamSink) provider.StreamError!provider.Finish {
        out.toolCall(.{
            .id = "call-display",
            .name = "display",
            .args_json = "{\"title\":\"Demo Card\",\"mime\":\"text/html\"," ++
                "\"content\":\"<div style='height:280px'>Hello artifact</div>\",\"caption\":\"Demo\"}",
        });
        return .tool_calls;
    }

    fn questionCall(out: provider.StreamSink) provider.StreamError!provider.Finish {
        out.toolCall(.{
            .id = "call-question",
            .name = "question",
            .args_json = "{}",
        });
        return .tool_calls;
    }

    fn sleepCall(self: *Fake, out: provider.StreamSink) provider.StreamError!provider.Finish {
        var buffer: [std.fs.max_path_bytes + 256]u8 = undefined;
        const args = std.mem.print(
            &buffer,
            "{f}",
            .{std.json.fmt(.{ .command = "sleep 60", .timeout = 120, .cwd = self.cwd }, .{})},
        ) catch return error.Provider;
        out.toolCall(.{ .id = "call-sleep", .name = "bash", .args_json = args });
        return .tool_calls;
    }

    /// Runs `script` with the built-in `lua` tool.
    fn luaCall(out: provider.StreamSink, script: []const u8) provider.StreamError!provider.Finish {
        var buffer: [16 * 1024]u8 = undefined;
        const args = std.mem.print(
            &buffer,
            "{f}",
            .{std.json.fmt(.{ .script = script }, .{})},
        ) catch return error.Provider;
        out.toolCall(.{ .id = "call-lua", .name = "lua", .args_json = args });
        return .tool_calls;
    }

    /// Runs `text` with bash in `cwd`.
    fn command(self: *Fake, out: provider.StreamSink, text: []const u8) provider.StreamError!provider.Finish {
        var buffer: [16 * 1024]u8 = undefined;
        const args = std.mem.print(
            &buffer,
            "{f}",
            .{std.json.fmt(.{ .command = text, .timeout = 60, .cwd = self.cwd }, .{})},
        ) catch return error.Provider;
        out.toolCall(.{ .id = "call-command", .name = "bash", .args_json = args });
        return .tool_calls;
    }

    fn lastUser(messages: []const provider.Message) []const u8 {
        var index = messages.len;
        while (index > 0) {
            index -= 1;
            switch (messages[index]) {
                .user => |prompt| return prompt.text,
                .post => |post| return post.text,
                else => {},
            }
        }
        return "";
    }
};

const testing = std.testing;

test "a job notice after the agent script gets the closing answer" {
    const model: models.Entry = .{ .name = "fake", .id = "fake", .provider = "fake", .max_output = 1024 };
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "agent" } },
        .{ .post = .{ .name = "job_end", .text = "the child agent ended" } },
    };
    var fake: Fake = .{ .io = testing.io };
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: provider.Diagnostics = .{};
    const request: provider.Request = .{ .system = "", .messages = &messages, .tools = .empty, .model = &model };
    const finish = try fake.asProvider().stream(request, recorder.sink(), &abort, &diagnostics);
    try testing.expectEqual(provider.Finish.stop, finish);
    try testing.expectEqual(0, recorder.calls.items.len);
    try testing.expectEqualStrings("done", recorder.text.items);
}

test "a task with instructions before a blank line runs the script after it" {
    const model: models.Entry = .{ .name = "fake", .id = "fake", .provider = "fake", .max_output = 1024 };
    const messages = [_]provider.Message{.{ .user = .{ .text = "Do this task.\nEnd with the answer.\n\nping" } }};
    var fake: Fake = .{ .io = testing.io };
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: provider.Diagnostics = .{};
    const request: provider.Request = .{ .system = "", .messages = &messages, .tools = .empty, .model = &model };
    const finish = try fake.asProvider().stream(request, recorder.sink(), &abort, &diagnostics);
    try testing.expectEqual(provider.Finish.stop, finish);
    try testing.expectEqualStrings("pong", recorder.text.items);
}

test "the message script sends its text to the agents it names" {
    const model: models.Entry = .{ .name = "fake", .id = "fake", .provider = "fake", .max_output = 1024 };
    const messages = [_]provider.Message{.{ .user = .{ .text = "message 1 check again" } }};
    var fake: Fake = .{ .io = testing.io };
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: provider.Diagnostics = .{};
    const request: provider.Request = .{ .system = "", .messages = &messages, .tools = .empty, .model = &model };
    const finish = try fake.asProvider().stream(request, recorder.sink(), &abort, &diagnostics);
    try testing.expectEqual(provider.Finish.tool_calls, finish);
    try testing.expectEqualStrings("agent__message", recorder.calls.items[0].name);
    try testing.expectEqualStrings("{\"to\":[1],\"text\":\"check again\"}", recorder.calls.items[0].args_json);
}

test "the wait script waits on the job it names" {
    const model: models.Entry = .{ .name = "fake", .id = "fake", .provider = "fake", .max_output = 1024 };
    const messages = [_]provider.Message{.{ .user = .{ .text = "wait 2" } }};
    var fake: Fake = .{ .io = testing.io };
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: provider.Diagnostics = .{};
    const request: provider.Request = .{ .system = "", .messages = &messages, .tools = .empty, .model = &model };
    const finish = try fake.asProvider().stream(request, recorder.sink(), &abort, &diagnostics);
    try testing.expectEqual(provider.Finish.tool_calls, finish);
    try testing.expectEqualStrings("job__wait", recorder.calls.items[0].name);
    try testing.expectEqualStrings("{\"id\":2,\"timeout\":120}", recorder.calls.items[0].args_json);
}

test "the image script writes a PNG and reads it" {
    const model: models.Entry = .{ .name = "fake", .id = "fake", .provider = "fake", .max_output = 1024 };
    const messages = [_]provider.Message{.{ .user = .{ .text = "image" } }};
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    var fake: Fake = .{ .io = testing.io, .cwd = tmp.path() };
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: provider.Diagnostics = .{};
    const request: provider.Request = .{ .system = "", .messages = &messages, .tools = .empty, .model = &model };
    const finish = try fake.asProvider().stream(request, recorder.sink(), &abort, &diagnostics);
    try testing.expectEqual(provider.Finish.tool_calls, finish);
    try testing.expectEqual(1, recorder.calls.items.len);
    try testing.expectEqualStrings("read", recorder.calls.items[0].name);

    const written = try tmp.dir.readFileAlloc(testing.io, "fake.png", testing.allocator, .unlimited);
    defer testing.allocator.free(written);
    try testing.expectEqualSlices(u8, png, written);
    const Args = struct { path: []const u8 };
    const parsed = try std.json.parseFromSlice(Args, testing.allocator, recorder.calls.items[0].args_json, .{});
    defer parsed.deinit();
    try testing.expectStringEndsWith(parsed.value.path, "/fake.png");
}

test "Fake openTranscriptionStream emits progressive interim words and final plus done on finish" {
    const model: models.Entry = .{
        .name = "fake-transcribe-stream",
        .id = "fake-transcribe-stream",
        .provider = "fake",
        .shape = .deepgram_ws,
        .max_output = 0,
    };
    var fake: Fake = .{ .io = testing.io, .gpa = testing.allocator, .transcript = "alpha beta gamma" };
    var abort: Latch = .{};
    var diag: provider.Diagnostics = .{};
    const s = try fake.asProvider().openTranscriptionStream(.{ .model = &model }, &abort, &diag);
    defer s.deinit();

    var arena_s: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_s.deinit();
    const arena = arena_s.allocator();

    try s.sendAudio("\x01\x00\x02\x00");
    const e1 = try s.nextEvent(arena);
    try testing.expectEqualStrings("alpha", e1.interim);

    try s.sendAudio("\x03\x00\x04\x00");
    const e2 = try s.nextEvent(arena);
    try testing.expectEqualStrings("alpha beta", e2.interim);

    try s.finish();
    const e3 = try s.nextEvent(arena);
    try testing.expectEqualStrings("alpha beta gamma", e3.final);
    const e4 = try s.nextEvent(arena);
    try testing.expect(e4 == .done);
}
