//! Private state that a process passes to the process that replaces it.
//!
//! The state goes through a pipe. It never reaches the file system, and child
//! processes do not inherit it. An environment variable identifies the pipe.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const workaround = @import("workaround.zig");

/// The process ID and the handle of the pipe, as in `4711:9`.
const variable = "JIG_HANDOVER";
const max_bytes = 64 * 1024;

pub const Options = struct {
    argv: []const []const u8,
    environ_map: *const std.process.Environ.Map,
    /// Files that stay open in the new process, with the same handles.
    files: []const Io.File = &.{},
};

/// The state that this process got, if any.
pub const Taken = struct {
    state: []const u8 = "",

    /// The state as a `T`, or null when the process did not get one.
    pub fn as(self: Taken, comptime T: type, arena: Allocator) ?T {
        if (self.state.len == 0) return null;
        return std.json.parseFromSliceLeaky(T, arena, self.state, .{ .ignore_unknown_fields = true }) catch null;
    }
};

/// Replaces this process and passes `state` to the new one, which gets it from
/// `take`. Returns only on failure. Fails when `state` is larger than a pipe
/// holds.
pub fn replace(arena: Allocator, io: Io, options: Options, state: anytype) anyerror {
    const file = try send(arena, io, state);
    defer file.close(io);
    var env = try options.environ_map.clone(arena);
    try env.put(variable, try arena.print("{d}:{d}", .{ processId(), file.handle }));
    const files = try std.mem.concat(arena, Io.File, &.{ options.files, &.{file} });
    comptime workaround.recheckAfter("0.17.1", "std.process.replace ignores inherit_files except on macOS");
    defer for (files) |kept| setCloseOnExec(kept, true) catch {};
    for (files) |kept| try setCloseOnExec(kept, false);
    return std.process.replace(io, .{
        .argv = options.argv,
        .environ_map = &env,
        .inherit_files = files,
    });
}

fn setCloseOnExec(file: Io.File, on: bool) !void {
    const flags: c_int = if (on) std.c.FD_CLOEXEC else 0;
    if (std.c.fcntl(file.handle, std.c.F.SETFD, flags) != 0) return error.Unexpected;
}

/// Reads the state that `replace` passed to this process, and removes the
/// variable from `environ` and `env`. Ignores a variable that was meant for
/// another process.
pub fn take(
    arena: Allocator,
    io: Io,
    environ: *std.process.Environ,
    env: *std.process.Environ.Map,
) !Taken {
    const value = env.get(variable) orelse return .{};
    const handle = handleFrom(value);
    _ = env.swapRemove(variable);
    environ.* = .{ .block = try env.createPosixBlock(arena, .{}) };
    const file: Io.File = .{ .handle = handle orelse return .{}, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    var reader = file.readerStreaming(io, &.{});
    return .{ .state = try reader.interface.allocRemaining(arena, .limited(max_bytes + 1)) };
}

fn handleFrom(value: []const u8) ?Io.File.Handle {
    const pid, const handle = std.mem.cutScalar(u8, value, ':') orelse return null;
    if ((std.fmt.parseInt(i64, pid, 10) catch return null) != processId()) return null;
    const number = std.fmt.parseInt(Io.File.Handle, handle, 10) catch return null;
    return if (number > 2) number else null;
}

/// The ID of this process, which stays the same when `replace` succeeds.
fn processId() i64 {
    return std.c.getpid();
}

/// The read end of a pipe that holds `state`.
fn send(arena: Allocator, io: Io, state: anytype) !Io.File {
    const bytes = try std.json.Stringify.valueAlloc(arena, state, .{});
    if (bytes.len > max_bytes) return error.HandoverTooLarge;
    comptime workaround.recheckAfter("0.17.1", "std.Io cannot create a pipe");
    const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    const read_end: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    errdefer read_end.close(io);
    const write_end: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = true } };
    defer write_end.close(io);
    try write_end.writeStreamingAll(io, bytes);
    return read_end;
}

const testing = std.testing;

test "a process gets the state that it was passed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const State = struct { token: []const u8, port: u16 = 0 };

    const token: [50_000]u8 = @splat('a');
    const file = try send(arena, testing.io, State{ .token = &token, .port = 7419 });
    var environ: std.process.Environ = .empty;
    var env: std.process.Environ.Map = .init(arena);
    try env.put(variable, try arena.print("{d}:{d}", .{ processId(), file.handle }));
    const taken = try take(arena, testing.io, &environ, &env);
    try testing.expect(!env.contains(variable));
    const state = taken.as(State, arena).?;
    try testing.expectEqualStrings(&token, state.token);
    try testing.expectEqual(7419, state.port);
    try testing.expectEqual(null, (try take(arena, testing.io, &environ, &env)).as(State, arena));
}

test "a process ignores a state that was passed to another process" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try send(arena, testing.io, .{ .id = 1 });
    defer file.close(testing.io);
    var environ: std.process.Environ = .empty;
    var env: std.process.Environ.Map = .init(arena);
    try env.put(variable, try arena.print("{d}:{d}", .{ processId() + 1, file.handle }));
    try testing.expectEqualStrings("", (try take(arena, testing.io, &environ, &env)).state);
    try testing.expect(!env.contains(variable));
    var reader = file.readerStreaming(testing.io, &.{});
    try testing.expectEqualStrings("{\"id\":1}", try reader.interface.allocRemaining(arena, .limited(64)));
}

test "a process that cannot be replaced keeps running" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    const missing: Options = .{ .argv = &.{"/nonexistent/jig"}, .environ_map = &env };
    try testing.expectEqual(error.FileNotFound, replace(arena, testing.io, missing, .{ .id = 1 }));
    const large = try arena.alloc(u8, max_bytes);
    @memset(large, 'a');
    try testing.expectEqual(error.HandoverTooLarge, replace(arena, testing.io, missing, .{ .text = large }));
}
