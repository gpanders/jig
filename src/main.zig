const std = @import("std");

const agent = @import("agent.zig");
const providers = @import("providers.zig");
const tui = @import("tui.zig");
const vaxis = @import("vaxis");

/// Restores the terminal before the default panic output when the program panics.
pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(message: []const u8, ret_addr: ?usize) noreturn {
    vaxis.recover();
    std.debug.defaultPanic(message, ret_addr);
}

pub const ConfigError = error{ MissingModel, UnknownModel, MissingAccountId, MissingApiToken };

/// Parses the command line and the environment. Returns the model name and the
/// provider, or an error whose text names the problem.
pub fn configure(args: []const [:0]const u8, env: std.process.Environ.Map) ConfigError!Model {
    var name: ?[]const u8 = null;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--model")) {
            if (index + 1 >= args.len) return error.MissingModel;
            name = args[index + 1];
            index += 1;
        }
    }
    const model = name orelse return error.MissingModel;
    if (std.mem.eql(u8, model, "fake")) return .{ .name = model, .kind = .fake };
    if (!std.mem.eql(u8, model, "deepseek-v4.1-flash")) return error.UnknownModel;
    if (env.get("CLOUDFLARE_ACCOUNT_ID") == null) return error.MissingAccountId;
    if (env.get("CLOUDFLARE_API_TOKEN") == null and env.get("CLOUDFLARE_AUTH_TOKEN") == null) return error.MissingApiToken;
    return .{ .name = model, .kind = .deepseek };
}

pub const Model = struct {
    name: []const u8,
    kind: enum { fake, deepseek },
};

pub const system_prompt =
    \\You are a coding assistant running in a terminal harness. Use the tools to
    \\read, write and edit files and to run commands. Read a file before you edit
    \\it and take edit positions from the OFFSET values that read prints. Paths are
    \\relative to the working directory. bash needs cwd and timeout. Be concise.
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_length = std.process.currentPath(io, &cwd_buffer) catch 0;
    const cwd = cwd_buffer[0..cwd_length];

    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const model = configure(argv, init.environ_map.*) catch |err| {
        const text = switch (err) {
            error.MissingModel => "--model NAME is required",
            error.UnknownModel => "unknown model; known models: deepseek-v4.1-flash, fake",
            error.MissingAccountId => "CLOUDFLARE_ACCOUNT_ID is not set",
            error.MissingApiToken => "CLOUDFLARE_API_TOKEN (or CLOUDFLARE_AUTH_TOKEN) is not set",
        };
        std.debug.print("{s}\n", .{text});
        std.process.exit(1);
    };

    switch (model.kind) {
        .deepseek => {
            std.debug.print("provider not implemented yet\n", .{});
            std.process.exit(1);
        },
        .fake => {
            const prompt = try std.fmt.allocPrint(gpa, "{s}Working directory: {s}", .{ system_prompt, cwd });
            defer gpa.free(prompt);

            var fake: providers.fake.Fake = .{ .io = io };
            try tui.run(gpa, io, init.environ_map, model.name, fake.asProvider(), cwd, prompt);
        },
    }
}

test {
    _ = @import("abort.zig");
    _ = @import("agent.zig");
    _ = @import("editor.zig");
    _ = @import("mailbox.zig");
    _ = @import("providers/fake.zig");
    _ = @import("tools.zig");
    _ = @import("tools/bash.zig");
    _ = @import("tools/edit.zig");
    _ = @import("tools/read.zig");
    _ = @import("tools/schema.zig");
    _ = @import("tools/write.zig");
    _ = @import("transcript.zig");
    _ = @import("tui.zig");
    _ = @import("view/block.zig");
    _ = @import("view/chrome.zig");
    _ = @import("view/prompt.zig");
    _ = @import("view/root.zig");
    _ = @import("view/tool.zig");
    _ = @import("view/transcript.zig");
}

const testing = std.testing;

fn environment(gpa: std.mem.Allocator, entries: []const [2][]const u8) !std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(gpa);
    for (entries) |entry| try map.put(entry[0], entry[1]);
    return map;
}

test "a missing model is reported" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    try testing.expectError(error.MissingModel, configure(&.{"rav"}, map));
}

test "an unknown model is reported" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    try testing.expectError(error.UnknownModel, configure(&.{ "rav", "--model", "gpt" }, map));
}

test "fake needs no credentials" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    const model = try configure(&.{ "rav", "--model", "fake" }, map);
    try testing.expectEqual(Model{ .name = "fake", .kind = .fake }, model);
}

test "a real model needs the account id and a token" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    try testing.expectError(error.MissingAccountId, configure(&.{ "rav", "--model", "deepseek-v4.1-flash" }, map));

    var with_id = try environment(testing.allocator, &.{.{ "CLOUDFLARE_ACCOUNT_ID", "1" }});
    defer with_id.deinit();
    try testing.expectError(error.MissingApiToken, configure(&.{ "rav", "--model", "deepseek-v4.1-flash" }, with_id));

    var full = try environment(testing.allocator, &.{
        .{ "CLOUDFLARE_ACCOUNT_ID", "1" },
        .{ "CLOUDFLARE_AUTH_TOKEN", "t" },
    });
    defer full.deinit();
    const model = try configure(&.{ "rav", "--model", "deepseek-v4.1-flash" }, full);
    try testing.expectEqualStrings("deepseek-v4.1-flash", model.name);
}
