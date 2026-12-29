const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const Latch = @import("../base/Latch.zig");
const workaround = @import("../base/workaround.zig");
const protocol = @import("../protocol/protocol.zig");
const wire = @import("../protocol/wire.zig");
const helpers = @import("../testing.zig");
const peer = @import("peer.zig");

pub const socket_name = "sock";
const pid_name = "pid";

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
    var final_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const final = try std.mem.print(&final_buf, "{s}/{s}", .{ root, pid_name });
    var file = try Io.Dir.cwd().createFileAtomic(io, final, .{ .permissions = .fromMode(0o600), .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data);
    try file.replace(io);
}

pub fn readPid(io: Io, root: []const u8) ?u32 {
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/{s}", .{ root, pid_name }) catch return null;
    var data_buf: [32]u8 = undefined;
    const raw = Io.Dir.cwd().readFile(io, path, &data_buf) catch return null;
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const pid = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (pid == 0) null else pid;
}

pub const RequestError = Allocator.Error || Io.ConcurrentError || error{
    /// No core accepts connections on the socket.
    Unreachable,
    /// The connection ended before the response.
    Disconnected,
    Timeout,
    /// The core answered with an error.
    Refused,
    /// The core sent a line that is not a message.
    Invalid,
};

/// Connects to the core that listens on `socket`, sends one request, and
/// returns its result. The caller owns the result.
pub fn request(
    gpa: Allocator,
    io: Io,
    socket: []const u8,
    method: protocol.Request.Method,
    timeout_ms: u64,
) RequestError!protocol.Response.Result {
    const address = unixAddress(socket) catch return error.Unreachable;
    const stream = address.connect(io) catch return error.Unreachable;
    defer stream.close(io);
    var timed_out: std.atomic.Value(bool) = .init(false);
    var timer = try io.concurrent(hangUpAfter, .{ io, stream, timeout_ms, &timed_out });
    defer timer.cancel(io);
    return exchange(gpa, io, stream, method) catch |err| if (timed_out.load(.acquire)) error.Timeout else err;
}

const only_request: protocol.RequestId = 0;

fn exchange(
    gpa: Allocator,
    io: Io,
    stream: net.Stream,
    method: protocol.Request.Method,
) RequestError!protocol.Response.Result {
    var out_buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    wire.writeRequest(&writer.interface, .{ .id = only_request, .method = method }) catch return error.Disconnected;
    writer.interface.flush() catch return error.Disconnected;

    var tag = std.meta.activeTag(method);
    var in_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    while (wire.readLine(&reader.interface, &line, wire.max_line_bytes) catch |err| return switch (err) {
        error.ReadFailed => error.Disconnected,
        error.LineTooLong => error.Invalid,
        error.OutOfMemory => error.OutOfMemory,
    }) |text| {
        const message = try wire.readMessage(gpa, text, .{ .ctx = &tag, .of = methodOf });
        if (message == .response and message.response.id == only_request) switch (message.response.outcome) {
            .result => |result| return result,
            .err => {
                message.deinit(gpa);
                return error.Refused;
            },
        };
        message.deinit(gpa);
    }
    return error.Disconnected;
}

fn methodOf(ctx: ?*anyopaque, id: protocol.RequestId) ?std.meta.Tag(protocol.Request.Method) {
    const tag: *const std.meta.Tag(protocol.Request.Method) = @ptrCast(@alignCast(ctx orelse return null));
    return if (id == only_request) tag.* else null;
}

/// Shuts `stream` down after `timeout_ms`, which ends a read that waits on it.
/// Sets `timed_out` first.
pub fn hangUpAfter(
    io: Io,
    stream: net.Stream,
    timeout_ms: u64,
    timed_out: *std.atomic.Value(bool),
) void {
    io.sleep(.fromMilliseconds(@intCast(@min(timeout_ms, std.math.maxInt(i64)))), .awake) catch return;
    timed_out.store(true, .release);
    // ziglint-ignore: Z026 -- the connection may have ended already
    stream.shutdown(io, .both) catch {};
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

/// How long an accept loop pauses after a failure. Without a free file
/// descriptor, the connection stays queued and each accept fails at once.
pub const accept_retry: Io.Duration = .fromMilliseconds(50);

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

    pub const Options = struct {
        decider: ?Decider = null,
        ui: ?Ui = null,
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
                error.ConnectionAborted => continue,
                else => {
                    self.io.sleep(accept_retry, .awake) catch return;
                    continue;
                },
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
        const incoming = wire.readRequest(arena, line) catch return;
        if (incoming.method != .sandbox_run) if (self.options.ui) |ui| return ui.serve(ui.ctx, line, stream, &reader);
        var abandoned: Abandoned = .{};
        const outcome: protocol.Response.Outcome = switch (incoming.method) {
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
        wire.writeMessage(&writer.interface, .{ .response = .{ .id = incoming.id, .outcome = outcome } }) catch return;
        writer.interface.flush() catch return;
    }

    fn watch(io: Io, reader: *net.Stream.Reader, abandoned: *Abandoned) void {
        _ = reader.interface.peekByte() catch |err| switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => if (reader.err) |failure| if (failure == error.Canceled) return,
        };
        abandoned.set(io);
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
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const temp = if (env.get("TMPDIR")) |dir| if (dir.len > 0) dir else null else null;
        const base = temp orelse base: {
            const len = confstr(darwin_user_temp_dir, &buffer, buffer.len);
            if (len == 0 or len > buffer.len) return error.NoTempDir;
            break :base buffer[0 .. len - 1];
        };
        var real_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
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

/// Removes the session directories in `parent` whose stored process id is this
/// process. Ignores `ui-*` directories.
pub fn removeOwned(gpa: Allocator, io: Io, parent: []const u8) void {
    const self_pid = std.math.cast(u32, std.c.getpid()) orelse return;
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
        if (std.mem.startsWith(u8, entry.name, "ui-")) continue;
        var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const sub = std.mem.print(&dir_buf, "{s}/{s}", .{ parent, entry.name }) catch continue;
        if (readPid(io, sub) != self_pid) continue;
        const copy = gpa.dupe(u8, entry.name) catch return;
        names.append(gpa, copy) catch {
            gpa.free(copy);
            return;
        };
    }
    // ziglint-ignore: Z026
    for (names.items) |name| dir.deleteTree(io, name) catch {};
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

test "the socket pauses before it accepts again after a failure" {
    const Failing = struct {
        var calls: std.atomic.Value(u32) = .init(0);
        var third: Io.Event = .unset;
        var waker: Io = undefined;

        fn accept(
            _: ?*anyopaque,
            _: net.Socket.Handle,
            _: net.Server.AcceptOptions,
        ) net.Server.AcceptError!net.Socket {
            if (calls.fetchAdd(1, .acq_rel) == 2) third.set(waker);
            return error.ProcessFdQuotaExceeded;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.netAccept = Failing.accept;
    Failing.waker = testing.io;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    const started = Io.Clock.awake.now(io);
    const socket = try Socket.listen(testing.allocator, io, tmp.path(), .{});
    defer socket.destroy();
    try Failing.third.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expect(started.untilNow(io, .awake).nanoseconds >= 2 * accept_retry.nanoseconds);
}

test "unixAddress rejects paths that exceed the platform sun_path limit" {
    const too_long: [105]u8 = @splat('a');
    if (builtin.os.tag.isDarwin()) {
        try testing.expectError(error.NameTooLong, unixAddress(&too_long));
    }
    const over_max: [net.UnixAddress.max_len]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, unixAddress(&over_max));
}
