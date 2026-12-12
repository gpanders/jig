//! Opens a URL in the user's web browser.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const Error = error{OpenFailed};

/// Opens `url` with the program that `$BROWSER` names, or with the system's default browser.
/// Returns when that program exits.
pub fn open(io: Io, env: *const std.process.Environ.Map, url: []const u8) Error!void {
    const argv: []const []const u8 = if (env.get("BROWSER")) |program|
        &.{ program, url }
    else switch (builtin.os.tag) {
        .macos => &.{ "open", url },
        .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", url },
        else => &.{ "xdg-open", url },
    };
    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.OpenFailed;
    const term = child.wait(io) catch return error.OpenFailed;
    switch (term) {
        .exited => |code| if (code != 0) return error.OpenFailed,
        else => return error.OpenFailed,
    }
}

const testing = std.testing;
const helpers = @import("../testing.zig");

test "open runs $BROWSER with the URL" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try helpers.TempDir.init(io);
    defer tmp.cleanup();
    const opened = try Io.Dir.path.join(arena, &.{ tmp.path(), "opened" });
    const script = try Io.Dir.path.join(arena, &.{ tmp.path(), "browser" });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = script,
        .data = try arena.print("#!/bin/sh\nprintf '%s' \"$1\" > '{s}'\n", .{opened}),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    var env = try tmp.env(arena);
    try env.put("BROWSER", script);

    try open(io, &env, "http://127.0.0.1:1/a?b=c&d=e");
    const text = try Io.Dir.cwd().readFileAlloc(io, opened, arena, .limited(256));
    try testing.expectEqualStrings("http://127.0.0.1:1/a?b=c&d=e", text);
}

test "open fails when the browser program does not exist or fails" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .init(arena_state.allocator());
    try env.put("BROWSER", "/nonexistent/browser");
    try testing.expectError(error.OpenFailed, open(io, &env, "http://127.0.0.1:1/"));
    if (builtin.os.tag == .windows) return;
    try env.put("BROWSER", "false");
    try env.put("PATH", "/usr/bin:/bin");
    try testing.expectError(error.OpenFailed, open(io, &env, "http://127.0.0.1:1/"));
}
