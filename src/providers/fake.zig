//! A scripted provider for offline UI and loop work.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const Latch = @import("../base/Latch.zig");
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
    /// The directory the tool calls work in.
    cwd: []const u8 = ".",
    /// Delay between characters for the `slow` script.
    slow_delay: std.Io.Duration = .fromSeconds(1),
    /// Fixed text returned by `transcribe`. Null formats media type and byte count.
    transcript: ?[]const u8 = null,
    /// Answers returned by `classify`.
    classification: provider.Classification = .{ .answers = &.{} },

    pub fn asProvider(self: *Fake) provider.Provider {
        return .{ .ctx = self, .streamFn = stream, .transcribeFn = transcribe, .classifyFn = classify };
    }

    fn classify(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        _: provider.ClassifyApiRequest,
        abort: *Latch,
        _: *provider.Diagnostics,
    ) provider.StreamError!provider.Classification {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        return if (abort.isSet()) error.Aborted else self.classification;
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
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&path_buffer, "{s}/fake.txt", .{self.cwd}) catch return error.Provider;
        var other_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const other = std.mem.print(&other_buffer, "{s}/other.txt", .{self.cwd}) catch return error.Provider;
        // The sink copies each call, so the arguments can live on the stack.
        var buffers: [4][std.Io.Dir.max_path_bytes + 256]u8 = undefined;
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
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&path_buffer, "{s}/fake.png", .{self.cwd}) catch return error.Provider;
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = png }) catch return error.Provider;
        var buffer: [std.Io.Dir.max_path_bytes + 32]u8 = undefined;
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
        var writer: std.Io.Writer = .fixed(&buffer);
        writer.writeAll("{\"to\":[") catch return error.Provider;
        var parts = std.mem.splitScalar(u8, script[0..space], ',');
        var first = true;
        while (parts.next()) |recipient| {
            if (!first) writer.writeByte(',') catch return error.Provider;
            first = false;
            writer.print("{f}", .{std.json.fmt(recipient, .{})}) catch return error.Provider;
        }
        writer.print("],\"text\":{f}}}", .{std.json.fmt(text, .{})}) catch return error.Provider;
        out.toolCall(.{ .id = "call-message", .name = "agent__message", .args_json = writer.buffered() });
        return .tool_calls;
    }

    /// Waits on the job whose number is `script`.
    fn waitJob(out: provider.StreamSink, script: []const u8) provider.StreamError!provider.Finish {
        const id = std.fmt.parseInt(u32, script, 10) catch return replyText(out, "wait needs a job number");
        var buffer: [96]u8 = undefined;
        const args = std.mem.print(
            &buffer,
            "{{\"script\":\"return assert(jig.tools.job.wait({{id={d},timeout=120}}))\"}}",
            .{id},
        ) catch return error.Provider;
        out.toolCall(.{ .id = "call-wait", .name = "lua", .args_json = args });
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
        var buffer: [std.Io.Dir.max_path_bytes + 256]u8 = undefined;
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
    const messages = [_]provider.Message{.{ .user = .{ .text = "message s/1 check again" } }};
    var fake: Fake = .{ .io = testing.io };
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: provider.Diagnostics = .{};
    const request: provider.Request = .{ .system = "", .messages = &messages, .tools = .empty, .model = &model };
    const finish = try fake.asProvider().stream(request, recorder.sink(), &abort, &diagnostics);
    try testing.expectEqual(provider.Finish.tool_calls, finish);
    try testing.expectEqualStrings("agent__message", recorder.calls.items[0].name);
    try testing.expectEqualStrings("{\"to\":[\"s/1\"],\"text\":\"check again\"}", recorder.calls.items[0].args_json);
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
    try testing.expectEqualStrings("lua", recorder.calls.items[0].name);
    try testing.expectEqualStrings(
        "{\"script\":\"return assert(jig.tools.job.wait({id=2,timeout=120}))\"}",
        recorder.calls.items[0].args_json,
    );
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
