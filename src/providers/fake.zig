//! A scripted provider for offline UI and loop work.

const std = @import("std");
const agent = @import("../agent.zig");
const provider = @import("../provider.zig");
const tools = @import("../tools.zig");
const Abort = @import("../abort.zig").Abort;

pub const Fake = struct {
    io: std.Io,
    /// Delay between characters for the `slow` script.
    slow_delay: std.Io.Duration = .fromSeconds(1),

    pub fn asProvider(self: *Fake) provider.Provider {
        return .{ .ctx = self, .stream = stream };
    }

    fn stream(
        ctx: *anyopaque,
        request: provider.Request,
        out: *provider.StreamSink,
        abort: *const Abort,
    ) provider.StreamError!provider.Finish {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        // A message after a tool result is the closing answer of the script.
        if (request.messages.len > 0 and request.messages[request.messages.len - 1] == .tool_result) {
            return say(out, "done");
        }
        const prompt = lastUser(request.messages);

        if (std.mem.eql(u8, prompt, "ping")) return say(out, "pong");
        if (std.mem.eql(u8, prompt, "tools")) return toolTour(out);
        if (std.mem.eql(u8, prompt, "sleep")) return sleepCall(out);
        if (std.mem.eql(u8, prompt, "slow")) return self.slow(out, abort);

        out.text_delta(out.ctx, prompt);
        return .stop;
    }

    fn toolTour(out: *provider.StreamSink) provider.StreamError!provider.Finish {
        out.text_delta(out.ctx, "running the tools");
        out.tool_call(out.ctx, .{
            .id = "call-read",
            .name = "read",
            .args_json = "{\"files\":[{\"path\":\"README.md\"}]}",
        });
        out.tool_call(out.ctx, .{
            .id = "call-write",
            .name = "write",
            .args_json = "{\"path\":\"fake.txt\",\"content\":\"hi\"}",
        });
        out.tool_call(out.ctx, .{
            .id = "call-edit",
            .name = "edit",
            .args_json = "{\"files\":[{\"path\":\"fake.txt\",\"changes\":[{\"pos\":0,\"old\":\"hi\",\"new\":\"ho\"}]}]}",
        });
        out.tool_call(out.ctx, .{
            .id = "call-bash",
            .name = "bash",
            .args_json = "{\"command\":\"echo fake\",\"timeout\":10,\"cwd\":\".\"}",
        });
        return .tool_calls;
    }

    fn slow(self: *Fake, out: *provider.StreamSink, abort: *const Abort) provider.StreamError!provider.Finish {
        var index: usize = 0;
        while (index < 60) : (index += 1) {
            out.text_delta(out.ctx, ".");
            // The wait ends at once when the abort signal is set.
            if (abort.wait(self.io, .{ .duration = .{ .raw = self.slow_delay, .clock = .awake } })) return error.Aborted;
        }
        return .stop;
    }

    fn say(out: *provider.StreamSink, text: []const u8) provider.Finish {
        out.text_delta(out.ctx, text);
        return .stop;
    }

    fn sleepCall(out: *provider.StreamSink) provider.Finish {
        out.tool_call(out.ctx, .{
            .id = "call-sleep",
            .name = "bash",
            .args_json = "{\"command\":\"sleep 60\",\"timeout\":120,\"cwd\":\".\"}",
        });
        return .tool_calls;
    }

    fn lastUser(messages: []const agent.Message) []const u8 {
        var index = messages.len;
        while (index > 0) {
            index -= 1;
            switch (messages[index]) {
                .user => |text| return text,
                else => {},
            }
        }
        return "";
    }
};
