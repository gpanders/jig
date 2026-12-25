const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const workaround = @import("../base/workaround.zig");
const protocol = @import("../protocol/protocol.zig");
const wire = @import("../protocol/wire.zig");
const helpers = @import("../testing.zig");
const peer = @import("peer.zig");

pub const socket_name = "sock";
const pid_name = "pid";
pub const max_transcribe_streams: u32 = 4;
pub const max_audio_frame_bytes: u32 = 64 * 1024;

pub fn unixAddress(path: []const u8) net.UnixAddress.InitError!net.UnixAddress {
    const max = if (builtin.os.tag.isDarwin()) 104 else net.UnixAddress.max_len;
    if (path.len >= max) return error.NameTooLong;
    return net.UnixAddress.init(path);
}

pub const max_line = 1024 * 1024;

pub const Check = protocol.SandboxRun;
pub const Checked = protocol.Checked;

pub const Abandoned = Latch;

pub const Decider = struct {
    ctx: *anyopaque,
    decide: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        check: Check,
        abandoned: *const Abandoned,
    ) Allocator.Error!Checked,
};

pub const Asker = struct {
    ctx: *anyopaque,
    ask: *const fn (ctx: *anyopaque, agent: []const u8, question: []const u8, ends: []const *const Latch) bool,
};

pub const Launcher = struct {
    program: []const u8,
    name: []const u8,
};

pub const Runtime = struct {
    root: []const u8,
    launcher: ?[:0]const u8 = null,

    pub fn create(
        gpa: Allocator,
        arena: Allocator,
        io: Io,
        env: *const std.process.Environ.Map,
        id: []const u8,
        launcher: ?Launcher,
    ) !Runtime {
        if (!isSafeName(id)) return error.InvalidName;
        const parent = try runtimeParent(arena, io, env);
        try ensurePrivateParent(io, parent);
        removeStale(gpa, io, parent);
        const root = try Io.Dir.path.join(arena, &.{ parent, id });
        const sock = try Io.Dir.path.join(arena, &.{ root, socket_name });
        if (socketAccepts(io, sock)) return error.AddressInUse;
        try Io.Dir.cwd().deleteTree(io, root);
        try Io.Dir.cwd().createDir(io, root, .fromMode(0o700));
        errdefer removeRoot(io, root);
        try writePid(io, root, std.c.getpid());
        const pin = launcher orelse return .{ .root = root };
        const path = try arena.printSentinel("{s}/{s}", .{ root, pin.name }, 0);
        try clone(gpa, io, pin.program, path);
        return .{ .root = root, .launcher = path };
    }
};

/// Moves the process into a new session, so that it and the processes it
/// starts have no controlling terminal. Does nothing when the process leads a
/// process group, as a shell's job does.
pub fn startSession() void {
    _ = std.c.setsid();
}

pub fn writePid(io: Io, root: []const u8, pid: std.c.pid_t) !void {
    var data_buf: [32]u8 = undefined;
    const data = try std.mem.print(&data_buf, "{d}", .{pid});
    var final_buf: [std.fs.max_path_bytes]u8 = undefined;
    const final = try std.mem.print(&final_buf, "{s}/{s}", .{ root, pid_name });
    var file = try Io.Dir.cwd().createFileAtomic(io, final, .{ .permissions = .fromMode(0o600), .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data);
    try file.replace(io);
}

pub fn readPid(io: Io, root: []const u8) ?u32 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/{s}", .{ root, pid_name }) catch return null;
    var data_buf: [32]u8 = undefined;
    const raw = Io.Dir.cwd().readFile(io, path, &data_buf) catch return null;
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const pid = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (pid == 0) null else pid;
}

/// Waits until the core that listens on `socket` has exited and released its
/// session. Returns false if it still runs after `timeout_ms`. Returns true at
/// once when no process id is stored next to the socket.
pub fn waitForExit(io: Io, socket: []const u8, timeout_ms: u64) Io.Cancelable!bool {
    const root = Io.Dir.path.dirname(socket) orelse return true;
    const started = Io.Clock.awake.now(io);
    const limit = @as(i96, timeout_ms) * std.time.ns_per_ms;
    while (processRuns(io, root)) {
        if (started.untilNow(io, .awake).nanoseconds >= limit) return false;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return true;
}

fn socketAccepts(io: Io, path: []const u8) bool {
    const address = unixAddress(path) catch return false;
    const stream = address.connect(io) catch return false;
    stream.close(io);
    return true;
}

pub fn isSafeName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.findScalar(u8, name, '/') == null;
}

pub fn ensurePrivateParent(io: Io, parent: []const u8) !void {
    _ = try Io.Dir.cwd().createDirPathStatus(io, parent, .fromMode(0o700));
    try verifyPrivateDir(io, parent);
}

pub fn verifyPrivateDir(io: Io, path: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
    defer dir.close(io);
    const uid, const mode = if (builtin.os.tag == .linux) blk: {
        var st: std.os.linux.Statx = undefined;
        if (std.c.statx(dir.handle, "", std.os.linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &st) != 0) {
            return error.Unexpected;
        }
        break :blk .{ st.uid, st.mode };
    } else blk: {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(dir.handle, &st) != 0) return error.Unexpected;
        break :blk .{ st.uid, st.mode };
    };
    if (uid != std.c.getuid()) return error.AccessDenied;
    if ((mode & 0o077) != 0) try dir.setPermissions(io, .fromMode(0o700));
}

pub fn removeRoot(io: Io, root: []const u8) void {
    // ziglint-ignore: Z026
    Io.Dir.cwd().deleteTree(io, root) catch {};
}

pub const Ui = struct {
    ctx: *anyopaque,
    serve: *const fn (
        ctx: *anyopaque,
        first: []const u8,
        stream: net.Stream,
        reader: *net.Stream.Reader,
    ) Io.Cancelable!void,
};

pub const TranscribeStream = struct {
    ctx: *anyopaque,
    sendAudioFn: *const fn (ctx: *anyopaque, pcm16: []const u8) Error!void,
    finishFn: *const fn (ctx: *anyopaque) Error!void,
    nextEventFn: *const fn (ctx: *anyopaque, arena: Allocator) Error!Event,
    lastErrorFn: ?*const fn (ctx: *anyopaque, out: []u8) []const u8 = null,
    closeFn: *const fn (ctx: *anyopaque) void,

    pub const Error = error{ Aborted, Failed, OutOfMemory };

    pub const Event = union(enum) {
        interim: []const u8,
        final: []const u8,
        done,
    };

    pub fn sendAudio(self: TranscribeStream, pcm16: []const u8) Error!void {
        return self.sendAudioFn(self.ctx, pcm16);
    }

    pub fn finish(self: TranscribeStream) Error!void {
        return self.finishFn(self.ctx);
    }

    pub fn nextEvent(self: TranscribeStream, arena: Allocator) Error!Event {
        return self.nextEventFn(self.ctx, arena);
    }

    pub fn lastError(self: TranscribeStream, out: []u8) []const u8 {
        const func = self.lastErrorFn orelse return "";
        return func(self.ctx, out);
    }

    pub fn close(self: TranscribeStream) void {
        self.closeFn(self.ctx);
    }
};

pub const Transcriber = struct {
    ctx: *anyopaque,
    open: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        req: protocol.TranscribeStreamRequest,
        abort: *Latch,
    ) OpenOutcome,
    shutdown: ?*Io.Event = null,

    pub const OpenOutcome = union(enum) {
        ok: struct {
            stream: TranscribeStream,
            model: []const u8,
            sample_rate: u32,
        },
        err: protocol.Response.Error,
        oom,
    };
};

pub const Socket = struct {
    gpa: Allocator,
    io: Io,
    server: net.Server,
    options: Options,
    /// The path of the socket, owned by `gpa`.
    path: []const u8,
    accepting: ?Io.Future(void) = null,
    answering: Io.Group = .init,
    stopped: std.atomic.Value(bool) = .init(false),
    stop_latch: Latch = .{},
    active_transcribe_streams: std.atomic.Value(u32) = .init(0),

    pub const Options = struct {
        decider: ?Decider = null,
        ui: ?Ui = null,
        transcriber: ?Transcriber = null,
        /// Returns whether the client on a connection may use the socket.
        /// The default admits only clients of the same user.
        admits: *const fn (net.Socket.Handle) bool = peer.sameUser,
    };

    pub fn listen(gpa: Allocator, io: Io, root: []const u8, options: Options) !*Socket {
        const path = try Io.Dir.path.join(gpa, &.{ root, socket_name });
        errdefer gpa.free(path);
        const address = try unixAddress(path);
        var server = try address.listen(io, .{});
        errdefer {
            server.deinit(io);
            Io.Dir.cwd().deleteFile(io, path) catch {};
        }
        return serve(gpa, io, server, options, path);
    }

    fn serve(gpa: Allocator, io: Io, server: net.Server, options: Options, path: []const u8) !*Socket {
        const self = try gpa.create(Socket);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .server = server, .options = options, .path = path };
        self.accepting = try io.concurrent(accept, .{self});
        return self;
    }

    pub fn stop(self: *Socket) void {
        comptime workaround.recheckAfter(
            "0.17.1",
            "Io.Threaded.netAcceptPosix starts its cancelable syscall once, outside the loop, " ++
                "so canceling a blocked accept can hang when a connection arrives at the same time",
        );
        if (self.stopped.swap(true, .acq_rel)) return;
        self.stop_latch.set(self.io);
        const prev = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(prev);
        const stream: net.Stream = .{ .socket = self.server.socket };
        // ziglint-ignore: Z026 -- listening sockets on Darwin and simulated Io return SocketUnconnected
        stream.shutdown(self.io, .both) catch {};
        var waker = self.io.concurrent(wake, .{self}) catch blk: {
            self.wake();
            break :blk null;
        };
        if (self.accepting) |*task| task.cancel(self.io);
        self.server.deinit(self.io);
        if (waker) |*task| task.cancel(self.io);
        self.answering.cancel(self.io);
    }

    pub fn destroy(self: *Socket) void {
        self.stop();
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }

    /// Connects to the socket and closes, so that a blocked accept returns.
    fn wake(self: *Socket) void {
        const address = unixAddress(self.path) catch return;
        const stream = address.connect(self.io) catch return;
        stream.close(self.io);
    }

    fn accept(self: *Socket) void {
        while (!self.stopped.load(.acquire)) {
            const stream = self.server.accept(self.io) catch |err| switch (err) {
                error.Canceled, error.SocketNotListening => return,
                else => continue,
            };
            if (self.stopped.load(.acquire)) {
                stream.close(self.io);
                return;
            }
            if (!self.options.admits(stream.socket.handle)) {
                stream.close(self.io);
                continue;
            }
            self.answering.concurrent(self.io, answer, .{ self, stream }) catch {
                stream.close(self.io);
            };
        }
    }

    fn answer(self: *Socket, stream: net.Stream) Io.Cancelable!void {
        defer stream.close(self.io);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var in_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &in_buffer);
        const line = readLine(arena, &reader.interface) catch return;
        const request = wire.readRequest(arena, line) catch return;
        if (request.method == .transcribe_stream) {
            self.handleTranscribeStream(arena, request.id, request.method.transcribe_stream, stream, &reader);
            return;
        }
        if (request.method != .sandbox_run) if (self.options.ui) |ui| return ui.serve(ui.ctx, line, stream, &reader);
        var abandoned: Abandoned = .{};
        const outcome: protocol.Response.Outcome = switch (request.method) {
            .sandbox_run => |check| outcome: {
                const decider = self.options.decider orelse break :outcome .{
                    .err = .{ .code = .unsupported, .message = "no command of the core has rules" },
                };
                var watching = self.io.concurrent(
                    watch,
                    .{ self.io, &reader, &abandoned },
                ) catch break :outcome .{ .err = .{ .code = .busy } };
                defer watching.cancel(self.io);
                break :outcome if (decider.decide(decider.ctx, arena, check, &abandoned)) |checked|
                    .{ .result = .{ .sandbox_run = checked } }
                else |_|
                    .{ .err = .{ .code = .busy } };
            },
            else => .{ .err = .{ .code = .unsupported, .message = "the socket of the core offers sandbox_run only" } },
        };
        if (abandoned.isSet()) return;
        var out_buffer: [4096]u8 = undefined;
        var writer = stream.writer(self.io, &out_buffer);
        wire.writeMessage(&writer.interface, .{ .response = .{ .id = request.id, .outcome = outcome } }) catch return;
        writer.interface.flush() catch return;
    }

    fn watch(io: Io, reader: *net.Stream.Reader, abandoned: *Abandoned) void {
        _ = reader.interface.peekByte() catch |err| switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => if (reader.err) |failure| if (failure == error.Canceled) return,
        };
        abandoned.set(io);
    }

    fn tryAcquireTranscribeSlot(self: *Socket) bool {
        var cur = self.active_transcribe_streams.load(.acquire);
        while (cur < max_transcribe_streams) {
            if (self.active_transcribe_streams.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire)) |actual| {
                cur = actual;
            } else {
                return true;
            }
        }
        return false;
    }

    fn writeJsonLine(writer: *Io.Writer, value: anytype) void {
        var jw: std.json.Stringify = .{ .writer = writer };
        jw.write(value) catch return;
        writer.writeByte('\n') catch return;
        writer.flush() catch return;
    }

    fn handleTranscribeStream(
        self: *Socket,
        arena: Allocator,
        request_id: protocol.RequestId,
        req: protocol.TranscribeStreamRequest,
        stream: net.Stream,
        reader: *net.Stream.Reader,
    ) void {
        var out_buffer: [4096]u8 = undefined;
        var writer = stream.writer(self.io, &out_buffer);

        const transcriber = self.options.transcriber orelse {
            wire.writeMessage(&writer.interface, .{ .response = .{
                .id = request_id,
                .outcome = .{ .err = .{ .code = .unsupported, .message = "streaming transcription is not available" } },
            } }) catch return;
            writer.interface.flush() catch return;
            return;
        };
        if (!self.tryAcquireTranscribeSlot()) {
            wire.writeMessage(&writer.interface, .{ .response = .{
                .id = request_id,
                .outcome = .{ .err = .{ .code = .busy, .message = "too many active transcription streams" } },
            } }) catch return;
            writer.interface.flush() catch return;
            return;
        }
        defer _ = self.active_transcribe_streams.fetchSub(1, .acq_rel);

        var abort: Latch = .{};
        var done_event: Io.Event = .unset;
        var stop_watcher = self.io.concurrent(
            watchTranscribeShutdown,
            .{ self.io, &self.stop_latch, transcriber.shutdown, &done_event, &abort, stream },
        ) catch {
            wire.writeMessage(&writer.interface, .{ .response = .{
                .id = request_id,
                .outcome = .{ .err = .{ .code = .busy, .message = "cannot start shutdown watcher" } },
            } }) catch return;
            writer.interface.flush() catch return;
            return;
        };
        defer {
            done_event.set(self.io);
            stop_watcher.await(self.io);
        }

        const opened = switch (transcriber.open(transcriber.ctx, arena, req, &abort)) {
            .ok => |ok| ok,
            .err => |err_val| {
                wire.writeMessage(&writer.interface, .{ .response = .{
                    .id = request_id,
                    .outcome = .{ .err = err_val },
                } }) catch return;
                writer.interface.flush() catch return;
                return;
            },
            .oom => {
                wire.writeMessage(&writer.interface, .{ .response = .{
                    .id = request_id,
                    .outcome = .{ .err = .{ .code = .busy, .message = "out of memory" } },
                } }) catch return;
                writer.interface.flush() catch return;
                return;
            },
        };
        defer opened.stream.close();

        wire.writeMessage(&writer.interface, .{ .response = .{
            .id = request_id,
            .outcome = .{ .result = .{ .transcribe_stream = .{
                .model = opened.model,
                .sample_rate = opened.sample_rate,
            } } },
        } }) catch return;
        writer.interface.flush() catch return;

        var send_failed: std.atomic.Value(bool) = .init(false);
        var audio_task = self.io.concurrent(
            readTranscribeAudioFrames,
            .{ self.gpa, self.io, &reader.interface, opened.stream, &abort, &send_failed },
        ) catch {
            abort.set(self.io);
            writeJsonLine(&writer.interface, .{ .type = "error", .message = "failed to start audio reader" });
            return;
        };
        defer {
            abort.set(self.io);
            // ziglint-ignore: Z026 -- best-effort shutdown to unblock audio frame reader on exit
            stream.shutdown(self.io, .both) catch {};
            audio_task.await(self.io);
        }

        var event_arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer event_arena.deinit();
        var err_buf: [512]u8 = undefined;
        var emitted_terminal = false;
        while (!abort.isSet()) {
            _ = event_arena.reset(.retain_capacity);
            const event = opened.stream.nextEvent(event_arena.allocator()) catch |err| switch (err) {
                error.Aborted => break,
                else => {
                    const detail = opened.stream.lastError(&err_buf);
                    const msg = if (detail.len > 0) detail else @errorName(err);
                    writeJsonLine(&writer.interface, .{ .type = "error", .message = msg });
                    emitted_terminal = true;
                    break;
                },
            };
            switch (event) {
                .interim => |text| writeJsonLine(&writer.interface, .{ .type = "interim", .text = text }),
                .final => |text| writeJsonLine(&writer.interface, .{ .type = "final", .text = text }),
                .done => {
                    writeJsonLine(&writer.interface, .{ .type = "done" });
                    emitted_terminal = true;
                    break;
                },
            }
        }
        if (!emitted_terminal and send_failed.load(.acquire)) {
            const detail = opened.stream.lastError(&err_buf);
            const msg = if (detail.len > 0) detail else "audio send failed";
            writeJsonLine(&writer.interface, .{ .type = "error", .message = msg });
        }
    }

    fn watchTranscribeShutdown(
        io: Io,
        sock_stop: *Latch,
        core_stop: ?*Io.Event,
        done_event: *Io.Event,
        abort: *Latch,
        stream: net.Stream,
    ) void {
        const Watch = union(enum) {
            done: Io.Cancelable!void,
            sock: bool,
            core: Io.Cancelable!void,
        };
        var buf: [3]Watch = undefined;
        var select: Io.Select(Watch) = .init(io, &buf);
        defer select.cancelDiscard();
        select.concurrent(.done, Io.Event.wait, .{ done_event, io }) catch return;
        select.concurrent(.sock, Latch.wait, .{ sock_stop, io, .none }) catch return;
        if (core_stop) |c| {
            select.concurrent(.core, Io.Event.wait, .{ c, io }) catch return;
        }
        while (true) switch (select.await() catch return) {
            .done => return,
            .sock => |set| if (set) {
                abort.set(io);
                // ziglint-ignore: Z026 -- best-effort shutdown on socket stop
                stream.shutdown(io, .both) catch {};
                return;
            },
            .core => |res| {
                res catch return;
                abort.set(io);
                // ziglint-ignore: Z026 -- best-effort shutdown on core stop
                stream.shutdown(io, .both) catch {};
                return;
            },
        };
    }

    fn readTranscribeAudioFrames(
        gpa: Allocator,
        io: Io,
        reader: *Io.Reader,
        stream_handle: TranscribeStream,
        abort: *Latch,
        send_failed: *std.atomic.Value(bool),
    ) void {
        const frame_buf = gpa.alloc(u8, max_audio_frame_bytes) catch {
            send_failed.store(true, .release);
            abort.set(io);
            return;
        };
        defer gpa.free(frame_buf);

        while (!abort.isSet()) {
            var len_buf: [4]u8 = undefined;
            reader.readSliceAll(&len_buf) catch {
                abort.set(io);
                return;
            };
            const frame_len = std.mem.readInt(u32, &len_buf, .little);
            if (frame_len == 0) {
                stream_handle.finish() catch |err| {
                    if (err != error.Aborted) send_failed.store(true, .release);
                    abort.set(io);
                    return;
                };
                while (!abort.isSet()) {
                    _ = reader.takeByte() catch {
                        abort.set(io);
                        return;
                    };
                }
                return;
            }
            if (frame_len > max_audio_frame_bytes) {
                abort.set(io);
                return;
            }
            const slice = frame_buf[0..frame_len];
            reader.readSliceAll(slice) catch {
                abort.set(io);
                return;
            };
            stream_handle.sendAudio(slice) catch |err| {
                if (err != error.Aborted) send_failed.store(true, .release);
                abort.set(io);
                return;
            };
        }
    }
};

fn readLine(arena: Allocator, reader: *Io.Reader) error{ TooLarge, Disconnected, OutOfMemory }![]const u8 {
    var line: Io.Writer.Allocating = .init(arena);
    _ = reader.streamDelimiterLimit(&line.writer, '\n', .limited(max_line)) catch |err| return switch (err) {
        error.StreamTooLong => error.TooLarge,
        error.ReadFailed => error.Disconnected,
        error.WriteFailed => error.OutOfMemory,
    };
    _ = reader.takeByte() catch return error.Disconnected;
    return line.written();
}

extern "c" fn confstr(name: c_int, buffer: [*]u8, len: usize) usize;
const darwin_user_temp_dir = 65537;

pub fn runtimeParent(arena: Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
    if (builtin.os.tag.isDarwin()) {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const temp = if (env.get("TMPDIR")) |dir| if (dir.len > 0) dir else null else null;
        const base = temp orelse base: {
            const len = confstr(darwin_user_temp_dir, &buffer, buffer.len);
            if (len == 0 or len > buffer.len) return error.NoTempDir;
            break :base buffer[0 .. len - 1];
        };
        var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const real = real_buffer[0..try Io.Dir.cwd().realPathFile(io, base, &real_buffer)];
        if (std.mem.eql(u8, real, "/tmp") or std.mem.eql(u8, real, "/private/tmp")) {
            return arena.print("{s}/jig-{d}", .{ real, std.c.getuid() });
        }
        return arena.print("{s}/jig", .{real});
    }
    if (env.get("XDG_RUNTIME_DIR")) |dir| if (dir.len > 0) {
        const trimmed = std.mem.trimEnd(u8, dir, "/");
        return arena.print("{s}/jig", .{trimmed});
    };
    return arena.print("/tmp/jig-{d}", .{std.c.getuid()});
}

pub fn rootPath(arena: Allocator, io: Io, env: *const std.process.Environ.Map, id: []const u8) ![]const u8 {
    if (!isSafeName(id)) return error.InvalidName;
    const parent = try runtimeParent(arena, io, env);
    return Io.Dir.path.join(arena, &.{ parent, id });
}

const remove_batch_max = 256;

pub fn removeStale(gpa: Allocator, io: Io, parent: []const u8) void {
    removeMatching(gpa, io, parent, .stale);
}

pub fn removeOwned(gpa: Allocator, io: Io, parent: []const u8) void {
    const self_pid = std.math.cast(u32, std.c.getpid()) orelse return;
    removeMatching(gpa, io, parent, .{ .owned = self_pid });
}

fn removeMatching(gpa: Allocator, io: Io, parent: []const u8, filter: union(enum) { stale, owned: u32 }) void {
    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var entries = dir.iterate();
    while (names.items.len < remove_batch_max) {
        const entry = (entries.next(io) catch null) orelse break;
        if (entry.kind != .directory and entry.kind != .unknown) continue;
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const sub = std.mem.print(&dir_buf, "{s}/{s}", .{ parent, entry.name }) catch continue;
        const remove = switch (filter) {
            .stale => !isLiveRuntimeDir(io, sub),
            .owned => |pid| !std.mem.startsWith(u8, entry.name, "ui-") and readPid(io, sub) == pid,
        };
        if (!remove) continue;
        const copy = gpa.dupe(u8, entry.name) catch return;
        names.append(gpa, copy) catch {
            gpa.free(copy);
            return;
        };
    }
    // ziglint-ignore: Z026
    for (names.items) |name| dir.deleteTree(io, name) catch {};
}

fn isLiveRuntimeDir(io: Io, dir_path: []const u8) bool {
    var sock_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sock = std.mem.print(&sock_buf, "{s}/{s}", .{ dir_path, socket_name }) catch return true;
    if (Io.Dir.cwd().access(io, sock, .{})) |_| {
        return socketAccepts(io, sock);
    } else |_| {}
    return processRuns(io, dir_path);
}

/// Whether the process whose id is stored in `root` runs.
fn processRuns(io: Io, root: []const u8) bool {
    const pid = std.math.cast(std.c.pid_t, readPid(io, root) orelse return false) orelse return false;
    return alive(pid);
}

pub const LiveCore = struct {
    id: []const u8,
    socket: []const u8,
};

/// Returns the cores in `parent` whose sockets accept a connection.
pub fn liveCores(arena: Allocator, io: Io, parent: []const u8) Allocator.Error![]LiveCore {
    var live: std.ArrayList(LiveCore) = .empty;
    for (try candidateCores(arena, io, parent)) |core| {
        if (socketAccepts(io, core.socket)) try live.append(arena, core);
    }
    return live.items;
}

/// Returns the cores in `parent` without a connection to their sockets, so a
/// core in the result may have exited.
pub fn candidateCores(arena: Allocator, io: Io, parent: []const u8) Allocator.Error![]LiveCore {
    var list: std.ArrayList(LiveCore) = .empty;
    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return list.items;
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (entry.kind != .directory and entry.kind != .unknown) continue;
        if (std.mem.startsWith(u8, entry.name, "ui-")) continue;
        try list.append(arena, .{
            .id = try arena.dupe(u8, entry.name),
            .socket = try Io.Dir.path.join(arena, &.{ parent, entry.name, socket_name }),
        });
    }
    return list.items;
}

pub fn liveSocket(arena: Allocator, io: Io, parent: []const u8, id: []const u8) Allocator.Error!?[]const u8 {
    if (!isSafeName(id)) return null;
    const sock = try Io.Dir.path.join(arena, &.{ parent, id, socket_name });
    if (!socketAccepts(io, sock)) return null;
    return sock;
}

fn alive(pid: std.posix.pid_t) bool {
    std.posix.kill(pid, @fromBackingInt(0)) catch |err| return err == error.PermissionDenied;
    return true;
}

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

pub fn clone(gpa: Allocator, io: Io, from: []const u8, to: []const u8) !void {
    if (builtin.os.tag.isDarwin()) {
        const source = try gpa.dupeSentinel(u8, from, 0);
        defer gpa.free(source);
        const target = try gpa.dupeSentinel(u8, to, 0);
        defer gpa.free(target);
        if (clonefile(source, target, 0) == 0) return;
    }
    try Io.Dir.cwd().copyFile(from, Io.Dir.cwd(), to, io, .{});
}

pub fn checkOf(_: ?*anyopaque, _: protocol.RequestId) ?std.meta.Tag(protocol.Request.Method) {
    return .sandbox_run;
}

const testing = std.testing;

const TestCore = struct {
    io: Io,
    tmp: helpers.TempDir,
    socket_set: *Socket,
    socket: []const u8,
    ui: ?Ui = null,
    env: []const []const u8 = &.{},
    args: std.atomic.Value(usize) = .init(0),
    calls: std.atomic.Value(usize) = .init(0),
    wait: bool = false,
    abandoned: Io.Event = .unset,

    fn init(self: *TestCore, arena: Allocator, io: Io, ui: ?Ui) !void {
        self.* = .{
            .io = io,
            .tmp = try .init(io),
            .socket_set = undefined,
            .socket = undefined,
            .ui = ui,
        };
        errdefer self.tmp.cleanup();
        const root = try arena.dupe(u8, self.tmp.path());
        self.socket = try Io.Dir.path.join(arena, &.{ root, socket_name });
        self.socket_set = try Socket.listen(
            testing.allocator,
            io,
            root,
            .{ .decider = .{ .ctx = self, .decide = decide }, .ui = self.ui },
        );
    }

    fn deinit(self: *TestCore) void {
        self.socket_set.destroy();
        self.tmp.cleanup();
        self.* = undefined;
    }

    fn decide(ctx: *anyopaque, _: Allocator, check: Check, abandoned: *const Abandoned) Allocator.Error!Checked {
        const self: *TestCore = @ptrCast(@alignCast(ctx));
        var total: usize = 0;
        for (check.args) |arg| total += arg.len;
        self.args.store(total, .release);
        _ = self.calls.fetchAdd(1, .acq_rel);
        if (self.wait) {
            while (!abandoned.isSet()) Io.sleep(
                self.io,
                .fromMilliseconds(1),
                .awake,
            ) catch return .{ .deny = "" };
            self.abandoned.set(self.io);
        }
        return .{ .allow = .{ .path = "/bin/true", .env = self.env } };
    }
};

fn sendRawOn(arena: Allocator, io: Io, socket: []const u8, line: []const u8) !?[]const u8 {
    const stream = try (try unixAddress(socket)).connect(io);
    defer stream.close(io);
    var out_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    // ziglint-ignore: Z026
    writer.interface.writeAll(line) catch {};
    // ziglint-ignore: Z026
    writer.interface.flush() catch {};
    var in_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var answer: Io.Writer.Allocating = .init(arena);
    _ = reader.interface.streamDelimiterLimit(&answer.writer, '\n', .limited(4 << 20)) catch return null;
    _ = reader.interface.takeByte() catch return null;
    return answer.written();
}

fn checkLine(arena: Allocator, arg_len: usize) ![]const u8 {
    const arg = try arena.alloc(u8, arg_len);
    @memset(arg, 'a');
    var line: Io.Writer.Allocating = .init(arena);
    try wire.writeRequest(
        &line.writer,
        .{ .id = 1, .method = .{ .sandbox_run = .{ .command = "tool", .args = &.{arg} } } },
    );
    return line.written();
}

test "the socket of the core answers a line of up to 1 MiB and closes on a longer one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var core: TestCore = undefined;
    try core.init(arena, testing.io, null);
    defer core.deinit();

    const large = (try sendRawOn(arena, testing.io, core.socket, try checkLine(arena, 200 * 1024))).?;
    try testing.expect(
        (try wire.readMessage(arena, large, .{ .of = checkOf })).response.outcome.result.sandbox_run == .allow,
    );
    try testing.expectEqual(200 * 1024, core.args.load(.acquire));

    try testing.expectEqual(null, try sendRawOn(arena, testing.io, core.socket, try checkLine(arena, max_line)));
    try testing.expectEqual(1, core.calls.load(.acquire));
}

test "the socket gives a client that is not a shim to the UI with its first line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Echo = struct {
        fn serve(
            ctx: *anyopaque,
            first: []const u8,
            stream: net.Stream,
            reader: *net.Stream.Reader,
        ) Io.Cancelable!void {
            const core: *TestCore = @ptrCast(@alignCast(ctx));
            var line: [64]u8 = undefined;
            const next = reader.interface.takeDelimiterInclusive('\n') catch return;
            const text = std.mem.print(&line, "{s} {s}", .{ first, next }) catch return;
            var out_buffer: [64]u8 = undefined;
            var writer = stream.writer(core.io, &out_buffer);
            writer.interface.writeAll(text) catch return;
            writer.interface.flush() catch return;
        }
    };
    var core: TestCore = undefined;
    try core.init(arena, testing.io, .{ .ctx = &core, .serve = Echo.serve });
    defer core.deinit();

    const detach = "{\"id\":1,\"method\":\"detach\"}";
    try testing.expectEqualStrings(
        detach ++ " {\"id\":2,\"method\":\"stop\"}",
        (try sendRawOn(arena, testing.io, core.socket, detach ++ "\n{\"id\":2,\"method\":\"stop\"}\n")).?,
    );
    const checked = (try sendRawOn(arena, testing.io, core.socket, try checkLine(arena, 1))).?;
    try testing.expect(
        (try wire.readMessage(arena, checked, .{ .of = checkOf })).response.outcome.result.sandbox_run == .allow,
    );
}

fn checkUnsupported(io: Io, root: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const set = try Socket.listen(testing.allocator, io, root, .{ .admits = helpers.Sim.admitsAny });
    defer set.destroy();

    const socket = try Io.Dir.path.join(arena, &.{ root, socket_name });
    const answer = (try sendRawOn(arena, io, socket, try checkLine(arena, 1))).?;
    const outcome = (try wire.readMessage(arena, answer, .{ .of = checkOf })).response.outcome;
    try testing.expectEqual(.unsupported, outcome.err.code);
}

test "a check on a socket without command rules is unsupported" {
    try helpers.Sim.onRealAndSimulated(testing.io, checkUnsupported);
}

test "a live core's socket is found directly by its session id and requires a listening socket" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const parent = tmp.path();

    const live_id = "20260101T000001-00000001";
    const live_dir = try Io.Dir.path.join(arena, &.{ parent, live_id });
    try Io.Dir.cwd().createDirPath(io, live_dir);
    try writePid(io, live_dir, std.c.getpid());
    const sock = try Socket.listen(testing.allocator, io, live_dir, .{});
    defer sock.destroy();

    const stale_id = "20260101T000002-00000002";
    const stale_dir = try Io.Dir.path.join(arena, &.{ parent, stale_id });
    try Io.Dir.cwd().createDirPath(io, stale_dir);
    try writePid(io, stale_dir, std.c.getpid());
    const stale_sock = try Socket.listen(testing.allocator, io, stale_dir, .{});
    stale_sock.destroy();

    try testing.expectEqualStrings(
        try Io.Dir.path.join(arena, &.{ live_dir, "sock" }),
        (try liveSocket(arena, io, parent, live_id)).?,
    );
    try testing.expectEqual(null, try liveSocket(arena, io, parent, stale_id));
    try testing.expectEqual(null, try liveSocket(arena, io, parent, "other"));
    try testing.expectEqual(null, try liveSocket(arena, io, parent, "../escape"));
    try testing.expectEqual(@as(?u32, @intCast(std.c.getpid())), readPid(io, live_dir));

    const ui_dir = try Io.Dir.path.join(arena, &.{ parent, "ui-live" });
    try Io.Dir.cwd().createDirPath(io, ui_dir);
    try writePid(io, ui_dir, std.c.getpid());
    const dead_ui_dir = try Io.Dir.path.join(arena, &.{ parent, "ui-dead" });
    try Io.Dir.cwd().createDirPath(io, dead_ui_dir);
    try writePid(io, dead_ui_dir, 2147483646);

    removeStale(testing.allocator, io, parent);
    try Io.Dir.cwd().access(io, live_dir, .{});
    try Io.Dir.cwd().access(io, ui_dir, .{});
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, stale_dir, .{}));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, dead_ui_dir, .{}));
}

test "runtimeParent uses jig under per-user dirs and jig-<uid> under /tmp" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();

    var env: std.process.Environ.Map = .init(arena);
    if (builtin.os.tag.isDarwin()) {
        try env.put("TMPDIR", tmp.path());
        try testing.expectEqualStrings(
            try Io.Dir.path.join(arena, &.{ tmp.path(), "jig" }),
            try runtimeParent(arena, io, &env),
        );
        try env.put("TMPDIR", "/tmp");
        try testing.expectEqualStrings(
            try arena.print("/private/tmp/jig-{d}", .{std.c.getuid()}),
            try runtimeParent(arena, io, &env),
        );
    } else {
        try env.put("XDG_RUNTIME_DIR", tmp.path());
        try testing.expectEqualStrings(
            try Io.Dir.path.join(arena, &.{ tmp.path(), "jig" }),
            try runtimeParent(arena, io, &env),
        );
        try testing.expect(env.swapRemove("XDG_RUNTIME_DIR"));
        try testing.expectEqualStrings(
            try arena.print("/tmp/jig-{d}", .{std.c.getuid()}),
            try runtimeParent(arena, io, &env),
        );
    }
}

test "removeOwned removes session dirs owned by this PID and keeps ui dirs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const parent = tmp.path();

    const owned = try Io.Dir.path.join(arena, &.{ parent, "sess-owned" });
    const other = try Io.Dir.path.join(arena, &.{ parent, "sess-other" });
    const ui_dir = try Io.Dir.path.join(arena, &.{ parent, "ui-self" });
    for ([_][]const u8{ owned, other, ui_dir }) |dir| try Io.Dir.cwd().createDirPath(io, dir);
    try writePid(io, owned, std.c.getpid());
    try writePid(io, other, 2147483646);
    try writePid(io, ui_dir, std.c.getpid());

    removeOwned(testing.allocator, io, parent);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, owned, .{}));
    try Io.Dir.cwd().access(io, other, .{});
    try Io.Dir.cwd().access(io, ui_dir, .{});
}

test "Runtime.create refuses to clobber a session directory with a listening socket" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const env = try tmp.env(arena);

    const rt: Runtime = try .create(testing.allocator, arena, io, &env, "sess-busy", null);
    defer removeRoot(io, rt.root);
    const sock = try Socket.listen(testing.allocator, io, rt.root, .{});
    defer sock.destroy();

    try testing.expectError(
        error.AddressInUse,
        Runtime.create(testing.allocator, arena, io, &env, "sess-busy", null),
    );
}

test "a line from a shim is at most 1 MiB with its newline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try arena.alloc(u8, max_line + 1);
    @memset(text, 'a');
    for ([_]struct { usize, bool }{ .{ 200 * 1024, true }, .{ max_line - 1, true }, .{ max_line, false } }) |case| {
        text[case[0]] = '\n';
        var reader: Io.Reader = .fixed(text[0 .. case[0] + 1]);
        if (case[1]) {
            try testing.expectEqual(case[0], (try readLine(arena, &reader)).len);
        } else {
            try testing.expectError(error.TooLarge, readLine(arena, &reader));
        }
        text[case[0]] = 'a';
    }
    for ([_][]const u8{ "", "{\"id\":1" }) |cut| {
        var reader: Io.Reader = .fixed(cut);
        try testing.expectError(error.Disconnected, readLine(arena, &reader));
    }
}

test "a check whose shim ends or sends more is abandoned" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var core: TestCore = undefined;
    try core.init(arena, testing.io, null);
    defer core.deinit();
    core.wait = true;

    for ([_]bool{ true, false }, 1..) |ends, round| {
        core.abandoned.reset();
        const stream = try (try unixAddress(core.socket)).connect(testing.io);
        defer stream.close(testing.io);
        var buffer: [4096]u8 = undefined;
        var writer = stream.writer(testing.io, &buffer);
        try writer.interface.writeAll(try checkLine(arena, 1));
        try writer.interface.flush();
        const deadline = Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(5));
        while (core.calls.load(.acquire) < round) {
            if (!Io.Clock.awake.now(testing.io).compare(.lt, deadline)) return error.Timeout;
            try Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        }
        if (ends) {
            try stream.shutdown(testing.io, .send);
        } else {
            try writer.interface.writeAll("x");
            try writer.interface.flush();
        }
        try core.abandoned.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    }
}

test "stop ends the checks that wait" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const Waiter = struct {
        io: Io,
        entered: Io.Event = .unset,

        const Self = @This();

        fn decide(ctx: *anyopaque, _: Allocator, _: Check, _: *const Abandoned) Allocator.Error!Checked {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.entered.set(self.io);
            while (true) {
                Io.sleep(self.io, .fromMilliseconds(1), .awake) catch {
                    return .{ .deny = "" };
                };
            }
        }
    };
    var waiter: Waiter = .{ .io = io };
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    const decider: Decider = .{ .ctx = &waiter, .decide = Waiter.decide };
    const set = try Socket.listen(testing.allocator, io, tmp.path(), .{ .decider = decider });
    defer set.destroy();

    const stream = try (try unixAddress(try Io.Dir.path.join(arena, &.{ tmp.path(), socket_name }))).connect(io);
    defer stream.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(try checkLine(arena, 1));
    try writer.interface.flush();
    try waiter.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    set.stop();
}

test "stop ends the accept task while clients keep connecting" {
    const io = testing.io;
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();

    const Connector = struct {
        io: Io,
        path: []const u8,
        done: *std.atomic.Value(bool),
        connected: *Io.Event,

        const Self = @This();

        fn run(self: *Self) void {
            while (!self.done.load(.acquire)) {
                const address = unixAddress(self.path) catch return;
                const stream = address.connect(self.io) catch continue;
                self.connected.set(self.io);
                stream.close(self.io);
            }
        }
    };

    for (0..16) |index| {
        const dir = try testing.allocator.print("{s}/{d}", .{ tmp.path(), index });
        defer testing.allocator.free(dir);
        _ = try Io.Dir.cwd().createDirPathStatus(io, dir, .default_dir);
        const path = try Io.Dir.path.join(testing.allocator, &.{ dir, socket_name });
        defer testing.allocator.free(path);
        const set = try Socket.listen(testing.allocator, io, dir, .{});
        defer set.destroy();
        var done: std.atomic.Value(bool) = .init(false);
        var connected: Io.Event = .unset;
        var connector: Connector = .{ .io = io, .path = path, .done = &done, .connected = &connected };
        var task = try io.concurrent(Connector.run, .{&connector});
        defer {
            done.store(true, .release);
            set.stop();
            task.await(io);
        }
        try connected.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
        const started = Io.Clock.awake.now(io);
        set.stop();
        const elapsed = started.untilNow(io, .awake);
        try testing.expect(elapsed.nanoseconds < 2 * std.time.ns_per_s);
    }
}

test "unixAddress rejects paths that exceed the platform sun_path limit" {
    const too_long: [105]u8 = @splat('a');
    if (builtin.os.tag.isDarwin()) {
        try testing.expectError(error.NameTooLong, unixAddress(&too_long));
    }
    const over_max: [net.UnixAddress.max_len]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, unixAddress(&over_max));
}

test "core.sock transcribe_stream relays interim/final/done, aborts on EOF and shutdown, and caps concurrency" {
    const io = testing.io;
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();

    var shutdown_event: Io.Event = .unset;

    const MockStream = struct {
        const Self = @This();
        gpa: Allocator,
        io: Io,
        abort: *Latch,
        ready: Io.Event = .unset,
        state: Locked(State) = .init(.{}),

        const State = struct {
            chunks: u32 = 0,
            sent_interim: u32 = 0,
            finished: bool = false,
            sent_final: bool = false,
        };

        fn sendAudio(ctx: *anyopaque, pcm16: []const u8) TranscribeStream.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.abort.isSet()) return error.Aborted;
            if (pcm16.len == 0) return;
            const g = self.state.lock(self.io);
            defer g.unlock(self.io);
            g.value.chunks += 1;
            self.ready.set(self.io);
        }

        fn finish(ctx: *anyopaque) TranscribeStream.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.abort.isSet()) return error.Aborted;
            const g = self.state.lock(self.io);
            defer g.unlock(self.io);
            g.value.finished = true;
            self.ready.set(self.io);
        }

        fn nextEvent(ctx: *anyopaque, arena: Allocator) TranscribeStream.Error!TranscribeStream.Event {
            const self: *Self = @ptrCast(@alignCast(ctx));
            while (true) {
                if (self.abort.isSet()) return error.Aborted;
                const action: enum { wait, interim, final, done } = blk: {
                    const g = self.state.lock(self.io);
                    defer g.unlock(self.io);
                    if (g.value.sent_interim < g.value.chunks) {
                        g.value.sent_interim += 1;
                        break :blk .interim;
                    }
                    if (g.value.finished and !g.value.sent_final) {
                        g.value.sent_final = true;
                        break :blk .final;
                    }
                    if (g.value.finished and g.value.sent_final) break :blk .done;
                    self.ready.reset();
                    break :blk .wait;
                };
                switch (action) {
                    .interim => return .{ .interim = try arena.dupe(u8, "one") },
                    .final => return .{ .final = try arena.dupe(u8, "one two") },
                    .done => return .done,
                    .wait => {
                        const Wait = union(enum) { ready: Io.Cancelable!void, stop: bool };
                        var buf: [2]Wait = undefined;
                        var select: Io.Select(Wait) = .init(self.io, &buf);
                        defer select.cancelDiscard();
                        select.concurrent(.ready, Io.Event.wait, .{ &self.ready, self.io }) catch return error.Aborted;
                        select.concurrent(
                            .stop,
                            Latch.wait,
                            .{ self.abort, self.io, .none },
                        ) catch return error.Aborted;
                        switch (select.await() catch return error.Aborted) {
                            .ready => |r| r catch return error.Aborted,
                            .stop => |set| if (set) return error.Aborted,
                        }
                    },
                }
            }
        }

        fn close(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const gpa = self.gpa;
            self.* = undefined;
            gpa.destroy(self);
        }
    };

    const Adapter = struct {
        const Self = @This();
        io: Io,

        fn open(
            ctx: *anyopaque,
            _: Allocator,
            req: protocol.TranscribeStreamRequest,
            abort: *Latch,
        ) Transcriber.OpenOutcome {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const s = testing.allocator.create(MockStream) catch return .oom;
            s.* = .{ .gpa = testing.allocator, .io = self.io, .abort = abort };
            return .{ .ok = .{
                .stream = .{
                    .ctx = s,
                    .sendAudioFn = MockStream.sendAudio,
                    .finishFn = MockStream.finish,
                    .nextEventFn = MockStream.nextEvent,
                    .closeFn = MockStream.close,
                },
                .model = "fake/fake-transcribe-stream",
                .sample_rate = req.sample_rate,
            } };
        }
    };

    var adapter: Adapter = .{ .io = io };
    const sock = try Socket.listen(testing.allocator, io, tmp.path(), .{
        .transcriber = .{
            .ctx = &adapter,
            .open = Adapter.open,
            .shutdown = &shutdown_event,
        },
    });
    defer sock.destroy();

    const sock_path = try Io.Dir.path.join(testing.allocator, &.{ tmp.path(), socket_name });
    defer testing.allocator.free(sock_path);
    const addr = try unixAddress(sock_path);

    {
        var client = try addr.connect(io);
        defer client.close(io);
        var r_buf: [4096]u8 = undefined;
        var w_buf: [4096]u8 = undefined;
        var sr = client.reader(io, &r_buf);
        var sw = client.writer(io, &w_buf);

        try wire.writeRequest(&sw.interface, .{
            .id = 1,
            .method = .{ .transcribe_stream = .{ .sample_rate = 16_000 } },
        });
        try sw.interface.flush();

        var arena_s: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_s.deinit();
        const head = try readLine(arena_s.allocator(), &sr.interface);
        try testing.expect(std.mem.find(u8, head, "fake/fake-transcribe-stream") != null);

        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u32, &hdr, 4, .little);
        try sw.interface.writeAll(&hdr);
        try sw.interface.writeAll("\x01\x00\x02\x00");
        try sw.interface.flush();

        const l1 = try readLine(arena_s.allocator(), &sr.interface);
        try testing.expect(std.mem.find(u8, l1, "\"type\":\"interim\"") != null);
        try testing.expect(std.mem.find(u8, l1, "\"one\"") != null);

        std.mem.writeInt(u32, &hdr, 0, .little);
        try sw.interface.writeAll(&hdr);
        try sw.interface.flush();

        const l2 = try readLine(arena_s.allocator(), &sr.interface);
        try testing.expect(std.mem.find(u8, l2, "\"type\":\"final\"") != null);
        try testing.expect(std.mem.find(u8, l2, "\"one two\"") != null);

        const l3 = try readLine(arena_s.allocator(), &sr.interface);
        try testing.expect(std.mem.find(u8, l3, "\"type\":\"done\"") != null);
    }

    const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(10));
    while (sock.active_transcribe_streams.load(.acquire) > 0) {
        try testing.expect(Io.Clock.awake.now(io).nanoseconds < deadline.nanoseconds);
        try io.sleep(.fromMilliseconds(1), .awake);
    }

    var held: [max_transcribe_streams]net.Stream = undefined;
    var opened_count: usize = 0;
    defer for (held[0..opened_count]) |s| s.close(io);
    for (0..max_transcribe_streams) |i| {
        held[i] = try addr.connect(io);
        opened_count += 1;
        var r_buf: [1024]u8 = undefined;
        var w_buf: [1024]u8 = undefined;
        var sr = held[i].reader(io, &r_buf);
        var sw = held[i].writer(io, &w_buf);
        try wire.writeRequest(&sw.interface, .{ .id = 1, .method = .{ .transcribe_stream = .{} } });
        try sw.interface.flush();
        var arena_s: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_s.deinit();
        const line = try readLine(arena_s.allocator(), &sr.interface);
        try testing.expect(std.mem.find(u8, line, "\"result\"") != null);
    }

    {
        var extra = try addr.connect(io);
        defer extra.close(io);
        var r_buf: [1024]u8 = undefined;
        var w_buf: [1024]u8 = undefined;
        var sr = extra.reader(io, &r_buf);
        var sw = extra.writer(io, &w_buf);
        try wire.writeRequest(&sw.interface, .{ .id = 9, .method = .{ .transcribe_stream = .{} } });
        try sw.interface.flush();
        var arena_s: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_s.deinit();
        const line = try readLine(arena_s.allocator(), &sr.interface);
        try testing.expect(std.mem.find(u8, line, "\"code\":\"busy\"") != null);
    }

    shutdown_event.set(io);
    for (held[0..opened_count]) |s| {
        var r_buf: [64]u8 = undefined;
        var sr = s.reader(io, &r_buf);
        var arena_s: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_s.deinit();
        try testing.expectError(error.Disconnected, readLine(arena_s.allocator(), &sr.interface));
    }
}
