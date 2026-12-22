//! Opens a URL in the user's web browser.

const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");

const helpers = @import("../testing.zig");

pub const Error = error{ InvalidUrl, OpenFailed, Canceled };

/// Opens `url` with the program that `$BROWSER` specifies, or with the system's default browser.
/// Accepts only `http://` and `https://` URLs without whitespace or control characters.
/// Returns when that program exits.
pub fn open(io: Io, env: *const std.process.Environ.Map, url: []const u8) Error!void {
    if (!isSafeUrl(url)) return error.InvalidUrl;
    const argv = resolveCommand(env, url) orelse return error.OpenFailed;
    var child = std.process.spawn(io, .{
        .argv = &argv,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.OpenFailed;
    const term = child.wait(io) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        return error.OpenFailed;
    };
    switch (term) {
        .exited => |code| if (code != 0) return error.OpenFailed,
        else => return error.OpenFailed,
    }
}

/// Returns whether `url` is a printable ASCII `http://` or `https://` URL with a host.
pub fn isSafeUrl(url: []const u8) bool {
    if (url.len == 0) return false;
    for (url) |byte| {
        if (byte <= 0x20 or byte >= 0x7f) return false;
    }
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        return false;
    }
    const host = uri.host orelse return false;
    var host_buf: [256]u8 = undefined;
    const raw_host = host.toRaw(&host_buf) catch return false;
    return raw_host.len > 0;
}

fn resolveCommand(env: *const std.process.Environ.Map, url: []const u8) ?[2][]const u8 {
    if (nonEmptyEnv(env, "BROWSER")) |program| return .{ program, url };
    if (builtin.os.tag == .macos) return .{ "open", url };
    if (!hasDisplay(env)) return null;
    return .{ "xdg-open", url };
}

fn hasDisplay(env: *const std.process.Environ.Map) bool {
    return nonEmptyEnv(env, "DISPLAY") != null or nonEmptyEnv(env, "WAYLAND_DISPLAY") != null;
}

fn nonEmptyEnv(env: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const value = env.get(key) orelse return null;
    return if (value.len > 0) value else null;
}

const testing = std.testing;

test "open runs $BROWSER with the URL" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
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

test "open rejects non-HTTP URLs and URLs with whitespace or control bytes" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .init(arena_state.allocator());
    try env.put("BROWSER", "/nonexistent/browser");

    for ([_][]const u8{
        "",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "-a",
        "http:///no-host",
        "https://example.com/a b",
        "https://example.com/a\nb",
        "https://example.com/a\x1bb",
    }) |bad| {
        try testing.expectError(error.InvalidUrl, open(io, &env, bad));
    }
}

test "open fails when the browser program does not exist or fails" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .init(arena_state.allocator());
    try env.put("BROWSER", "/nonexistent/browser");
    try testing.expectError(error.OpenFailed, open(io, &env, "http://127.0.0.1:1/"));
    try env.put("BROWSER", "false");
    try env.put("PATH", "/usr/bin:/bin");
    try testing.expectError(error.OpenFailed, open(io, &env, "http://127.0.0.1:1/"));
}

test "empty BROWSER is ignored and display detection requires a non-empty variable" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .init(arena_state.allocator());
    try env.put("BROWSER", "");
    try testing.expect(!hasDisplay(&env));
    try env.put("DISPLAY", "");
    try testing.expect(!hasDisplay(&env));
    try env.put("WAYLAND_DISPLAY", "wayland-0");
    try testing.expect(hasDisplay(&env));
    try testing.expect(nonEmptyEnv(&env, "BROWSER") == null);

    if (builtin.os.tag != .macos) {
        _ = env.swapRemove("WAYLAND_DISPLAY");
        try testing.expectError(error.OpenFailed, open(testing.io, &env, "http://127.0.0.1:1/"));
    }
}

test "canceling open while $BROWSER runs returns Canceled" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const started = try Io.Dir.path.join(arena, &.{ tmp.path(), "started" });
    const script = try Io.Dir.path.join(arena, &.{ tmp.path(), "browser" });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = script,
        .data = try arena.print("#!/bin/sh\nprintf ok > '{s}'\nexec sleep 30\n", .{started}),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    var env = try tmp.env(arena);
    try env.put("BROWSER", script);
    try env.put("PATH", "/usr/bin:/bin");

    var task = try io.concurrent(open, .{ io, &env, "http://127.0.0.1:1/" });
    const deadline = Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(5));
    while (Io.Timestamp.now(io, .awake).nanoseconds < deadline.nanoseconds) {
        if (Io.Dir.cwd().readFileAlloc(io, started, arena, .limited(16))) |data| {
            if (data.len > 0) break;
        } else |_| {}
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expectError(error.Canceled, task.cancel(io));
}
