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

/// Parses the command line and the environment. Returns the model and how to
/// reach it, or an error whose text names the problem.
pub fn configure(args: []const [:0]const u8, env: std.process.Environ.Map) ConfigError!Model {
    var name: []const u8 = "deepseek-v4.1-flash";
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--model")) {
            if (index + 1 >= args.len) return error.MissingModel;
            name = args[index + 1];
            index += 1;
        }
    }
    if (std.mem.eql(u8, name, "fake")) return .{ .name = name, .kind = .fake };
    if (!std.mem.eql(u8, name, "deepseek-v4.1-flash")) return error.UnknownModel;
    return .{ .name = name, .kind = .{ .workers_ai = .{
        .id = "@cf/deepseek-ai/deepseek-v4.1-flash-1017",
        .account_id = env.get("CLOUDFLARE_ACCOUNT_ID") orelse return error.MissingAccountId,
        .token = env.get("CLOUDFLARE_API_TOKEN") orelse env.get("CLOUDFLARE_AUTH_TOKEN") orelse return error.MissingApiToken,
    } } };
}

pub const Model = struct {
    name: []const u8,
    kind: union(enum) {
        fake,
        workers_ai: struct { id: []const u8, account_id: []const u8, token: []const u8 },
    },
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
            error.MissingModel => "--model needs a NAME",
            error.UnknownModel => "unknown model; known models: deepseek-v4.1-flash, fake",
            error.MissingAccountId => "CLOUDFLARE_ACCOUNT_ID is not set",
            error.MissingApiToken => "CLOUDFLARE_API_TOKEN (or CLOUDFLARE_AUTH_TOKEN) is not set",
        };
        std.debug.print("{s}\n", .{text});
        std.process.exit(1);
    };

    const prompt = try std.fmt.allocPrint(gpa, "{s}Working directory: {s}", .{ system_prompt, cwd });
    defer gpa.free(prompt);

    switch (model.kind) {
        .workers_ai => |workers_ai| {
            const url = try providers.workers_ai.accountUrl(gpa, workers_ai.account_id);
            defer gpa.free(url);
            var client: providers.workers_ai.WorkersAi = .init(gpa, io, .{ .url = url, .token = workers_ai.token, .model = workers_ai.id });
            defer client.deinit();
            try tui.run(gpa, io, init.minimal.environ, init.environ_map, model.name, client.asProvider(), cwd, prompt);
        },
        .fake => {
            var fake: providers.fake.Fake = .{ .io = io, .cwd = cwd };
            try tui.run(gpa, io, init.minimal.environ, init.environ_map, model.name, fake.asProvider(), cwd, prompt);
        },
    }
}

test {
    _ = @import("abort.zig");
    _ = @import("agent.zig");
    _ = @import("editor.zig");
    _ = @import("tools.zig");
    _ = @import("tools/bash.zig");
    _ = @import("tools/edit.zig");
    _ = @import("tools/read.zig");
    _ = @import("tools/schema.zig");
    _ = @import("tools/write.zig");
    _ = @import("providers/workers_ai.zig");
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

test "a model flag without a name is reported" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    try testing.expectError(error.MissingModel, configure(&.{ "jig", "--model" }, map));
}

test "without a model flag the default model is used" {
    var map = try environment(testing.allocator, &.{
        .{ "CLOUDFLARE_ACCOUNT_ID", "1" },
        .{ "CLOUDFLARE_API_TOKEN", "t" },
    });
    defer map.deinit();
    const model = try configure(&.{"jig"}, map);
    try testing.expectEqualStrings("deepseek-v4.1-flash", model.name);
}

test "an unknown model is reported" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    try testing.expectError(error.UnknownModel, configure(&.{ "jig", "--model", "gpt" }, map));
}

test "fake needs no credentials" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    const model = try configure(&.{ "jig", "--model", "fake" }, map);
    try testing.expectEqualStrings("fake", model.name);
    try testing.expect(model.kind == .fake);
}

test "a real model needs the account id and a token" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    try testing.expectError(error.MissingAccountId, configure(&.{ "jig", "--model", "deepseek-v4.1-flash" }, map));

    var with_id = try environment(testing.allocator, &.{.{ "CLOUDFLARE_ACCOUNT_ID", "1" }});
    defer with_id.deinit();
    try testing.expectError(error.MissingApiToken, configure(&.{ "jig", "--model", "deepseek-v4.1-flash" }, with_id));

    var full = try environment(testing.allocator, &.{
        .{ "CLOUDFLARE_ACCOUNT_ID", "1" },
        .{ "CLOUDFLARE_AUTH_TOKEN", "t" },
    });
    defer full.deinit();
    const model = try configure(&.{ "jig", "--model", "deepseek-v4.1-flash" }, full);
    try testing.expectEqualStrings("deepseek-v4.1-flash", model.name);
    const workers_ai = model.kind.workers_ai;
    try testing.expectEqualStrings("@cf/deepseek-ai/deepseek-v4.1-flash-1017", workers_ai.id);
    try testing.expectEqualStrings("1", workers_ai.account_id);
    try testing.expectEqualStrings("t", workers_ai.token);
}

test "the API token wins over the auth token" {
    var map = try environment(testing.allocator, &.{
        .{ "CLOUDFLARE_ACCOUNT_ID", "1" },
        .{ "CLOUDFLARE_API_TOKEN", "api" },
        .{ "CLOUDFLARE_AUTH_TOKEN", "auth" },
    });
    defer map.deinit();
    try testing.expectEqualStrings("api", (try configure(&.{"jig"}, map)).kind.workers_ai.token);
}
