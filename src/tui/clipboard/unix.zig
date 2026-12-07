//! Temporary Linux/BSD clipboard image backend (`wl-paste` / `xclip`).
//!
//! TEMPORARY: Blocked on Kitty clipboard protocol (OSC 5522 / mode 5522)
//! support in libvaxis (tracked in squawkbox jig-ui/T-134). Remove or demote
//! once vaxis handles mode 5522 paste events natively over the terminal.

const std = @import("std");
const ui_content = @import("../../protocol/content.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const read_timeout_ms: i64 = 2000;

const mime_types = [_][]const u8{
    "image/png",
    "image/jpeg",
    "image/webp",
    "image/gif",
};

/// Reads an image from the Wayland (`wl-paste`) or X11 (`xclip`) clipboard,
/// bounded by `read_timeout_ms` so a stalled selection owner cannot hang the TUI.
pub fn readImageBytes(
    gpa: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
) Allocator.Error!?[]u8 {
    const wayland = if (env) |map|
        if (map.get("WAYLAND_DISPLAY")) |val| val.len > 0 else false
    else
        false;

    for (mime_types) |mime| {
        const argv: []const []const u8 = if (wayland)
            &.{ "wl-paste", "--no-newline", "--type", mime }
        else
            &.{ "xclip", "-selection", "clipboard", "-t", mime, "-o" };
        if (try runBounded(gpa, io, env, argv)) |bytes| {
            return bytes;
        }
    }
    return null;
}

fn runBounded(
    gpa: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    argv: []const []const u8,
) Allocator.Error!?[]u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var waited = false;
    defer if (!waited) child.kill(io);

    var done: Io.Event = .unset;
    const Watcher = struct {
        fn run(watcher_io: Io, target: *std.process.Child, finished: *Io.Event) void {
            finished.waitTimeout(watcher_io, .{ .duration = .{
                .raw = .fromMilliseconds(read_timeout_ms),
                .clock = .awake,
            } }) catch {
                target.kill(watcher_io);
            };
        }
    };
    var watch = io.concurrent(Watcher.run, .{ io, &child, &done }) catch null;
    defer {
        done.set(io);
        if (watch) |*future| future.await(io);
    }

    var stdout_buf: [8192]u8 = undefined;
    var reader = child.stdout.?.reader(io, &stdout_buf);
    const bytes = reader.interface.allocRemaining(
        gpa,
        .limited(ui_content.max_image_bytes + 1),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    errdefer gpa.free(bytes);

    const term = child.wait(io) catch {
        gpa.free(bytes);
        return null;
    };
    waited = true;
    done.set(io);

    switch (term) {
        .exited => |code| if (code != 0) {
            gpa.free(bytes);
            return null;
        },
        else => {
            gpa.free(bytes);
            return null;
        },
    }
    if (bytes.len == 0 or bytes.len > ui_content.max_image_bytes) {
        gpa.free(bytes);
        return null;
    }
    return bytes;
}
