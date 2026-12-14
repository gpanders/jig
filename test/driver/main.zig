const std = @import("std");
const driver_options = @import("driver_options");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const vaxis = @import("vaxis");
const paths = Io.Dir.path;

const usage = "usage: driver JIG DIR start | send JSON | settle [SECONDS] | state | " ++
    "screen [COLSxROWS [TEXT]] | trace JSON | record SCRIPT | stop";
const wait_step: Io.Duration = .fromMilliseconds(20);
const start_timeout: Io.Duration = .fromSeconds(10);
const screen_quiet: Io.Duration = .fromMilliseconds(300);
const default_size: vaxis.Winsize = .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 };

pub const std_options: std.Options = .{ .log_level = .err };

const Command = enum { start, send, settle, state, screen, trace, record, stop };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 4) fatal(usage, .{});
    const jig = argv[1];
    const dir = argv[2];
    const command = std.meta.stringToEnum(Command, argv[3]) orelse fatal(usage, .{});
    const rest = argv[4..];
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    const text: []const u8 = switch (command) {
        .start => blk: {
            if (rest.len != 0) fatal(usage, .{});
            start(arena, io, dir, jig) catch |err| fatal("start: {t}", .{err});
            break :blk sessionOf(arena, io, dir) catch |err| fatal("start: {t}", .{err});
        },
        .send => blk: {
            if (rest.len != 1) fatal(usage, .{});
            break :blk send(arena, io, dir, rest[0]) catch |err| fatal("send: {t}", .{err});
        },
        .settle => blk: {
            if (rest.len > 1) fatal(usage, .{});
            const seconds = if (rest.len == 1)
                std.fmt.parseInt(u32, rest[0], 10) catch fatal(usage, .{})
            else
                10;
            settle(arena, io, dir, .fromSeconds(seconds)) catch |err| fatal("settle: {t}", .{err});
            break :blk "";
        },
        .state => blk: {
            if (rest.len != 0) fatal(usage, .{});
            break :blk state(arena, io, dir) catch |err| fatal("state: {t}", .{err});
        },
        .screen => blk: {
            if (rest.len > 2) fatal(usage, .{});
            const size = if (rest.len >= 1) parseSize(rest[0]) orelse fatal(usage, .{}) else default_size;
            const until = if (rest.len == 2) rest[1] else null;
            break :blk screen(arena, io, dir, jig, size, until) catch |err| fatal("screen: {t}", .{err});
        },
        .trace => blk: {
            if (rest.len != 1) fatal(usage, .{});
            break :blk trace(arena, io, dir, rest[0]) catch |err| fatal("trace: {t}", .{err});
        },
        .record => blk: {
            if (rest.len != 1) fatal(usage, .{});
            break :blk record(arena, io, dir, rest[0]) catch |err| fatal("record: {t}", .{err});
        },
        .stop => blk: {
            if (rest.len != 0) fatal(usage, .{});
            stop(arena, io, dir) catch |err| fatal("stop: {t}", .{err});
            break :blk "";
        },
    };
    if (text.len > 0) try out.print("{s}\n", .{text});
    try out.flush();
}

fn start(arena: Allocator, io: Io, dir: []const u8, jig: []const u8) !void {
    if (sessionOf(arena, io, dir)) |_| return error.AlreadyRunning else |err| switch (err) {
        error.NotRunning => {},
        else => return err,
    }

    const cwd = Io.Dir.cwd();
    for ([_][]const u8{ "home", "tmp", "work" }) |name| {
        try cwd.createDirPath(io, try paths.join(arena, &.{ dir, name }));
    }

    const root = try cwd.realPathFileAlloc(io, dir, arena);
    const exe = try cwd.realPathFileAlloc(io, jig, arena);
    const env = try environment(arena, root);

    const log = try cwd.createFile(io, try paths.join(arena, &.{ root, "log" }), .{});
    defer log.close(io);
    _ = try std.process.spawn(io, .{
        .argv = &.{ exe, "serve", "--model", "fake", "--no-init" },
        .cwd = .{ .path = try paths.join(arena, &.{ root, "work" }) },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
        .pgid = 0,
    });

    try waitReady(arena, io, dir, start_timeout);
}

/// Returns once the core in `dir` accepts a connection.
fn waitReady(arena: Allocator, io: Io, dir: []const u8, timeout: Io.Duration) !void {
    const began = Io.Clock.awake.now(io);
    while (true) {
        if (Connection.open(arena, io, dir)) |connection| {
            connection.close(io);
            return;
        } else |err| switch (err) {
            error.NotRunning => {},
            else => return err,
        }
        if (began.untilNow(io, .awake).nanoseconds > timeout.nanoseconds) return error.Timeout;
        try io.sleep(wait_step, .awake);
    }
}

fn environment(arena: Allocator, root: []const u8) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(arena);
    const home = try paths.join(arena, &.{ root, "home" });
    const tmp = try paths.join(arena, &.{ root, "tmp" });
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", try paths.join(arena, &.{ home, ".config" }));
    try env.put("XDG_STATE_HOME", try paths.join(arena, &.{ home, ".local", "state" }));
    try env.put("XDG_DATA_HOME", try paths.join(arena, &.{ home, ".local", "share" }));
    try env.put("XDG_CACHE_HOME", try paths.join(arena, &.{ home, ".cache" }));
    try env.put("XDG_RUNTIME_DIR", tmp);
    try env.put("TMPDIR", tmp);
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin");
    try env.put("EDITOR", "true");
    try env.put("TERM", "xterm-256color");
    return env;
}

fn send(arena: Allocator, io: Io, dir: []const u8, request: []const u8) ![]const u8 {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, request, .{}) catch return error.InvalidRequest;
    if (parsed != .object or parsed.object.count() == 0) return error.InvalidRequest;
    if (parsed.object.contains("id")) return error.InvalidRequest;
    const connection = try Connection.open(arena, io, dir);
    defer connection.close(io);
    const trimmed = std.mem.trim(u8, request, " \t\r\n");
    return connection.call(arena, trimmed[1..]);
}

fn settle(arena: Allocator, io: Io, dir: []const u8, timeout: Io.Duration) !void {
    const began = Io.Clock.awake.now(io);
    while (true) {
        const connection = try Connection.open(arena, io, dir);
        const idle = try connection.idle(arena);
        connection.close(io);
        if (idle) return;
        if (began.untilNow(io, .awake).nanoseconds > timeout.nanoseconds) return error.Timeout;
        try io.sleep(wait_step, .awake);
    }
}

fn state(arena: Allocator, io: Io, dir: []const u8) ![]const u8 {
    const connection = try Connection.open(arena, io, dir);
    defer connection.close(io);
    var out: Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    try writer.writeAll("{\"agents\":[");
    for (connection.agents, 0..) |agent, index| {
        if (index > 0) try writer.writeAll(",");
        const metadata = agent.object.get("agent") orelse return error.InvalidReply;
        const id = (metadata.object.get("id") orelse return error.InvalidReply).string;
        const run = agent.object.get("state") orelse return error.InvalidReply;
        try writer.print("{{\"agent\":{f},\"state\":{f},\"messages\":[", .{
            std.json.fmt(metadata, .{}), std.json.fmt(run, .{}),
        });
        const replay = try arena.print(
            "\"method\":\"replay\",\"params\":{{\"agent\":{f}}}}}",
            .{std.json.fmt(id, .{})},
        );
        const reply = try std.json.parseFromSliceLeaky(Value, arena, try connection.call(arena, replay), .{});
        if (reply.object.get("error")) |err| return replyError(err);
        var count: usize = 0;
        while (true) {
            const line = try connection.readLine(arena);
            const message = try std.json.parseFromSliceLeaky(Value, arena, line, .{});
            if (message != .object) continue;
            const method = message.object.get("method") orelse continue;
            const from = message.object.get("agent") orelse continue;
            if (method != .string or from != .string or !std.mem.eql(u8, from.string, id)) continue;
            if (std.mem.eql(u8, method.string, "replay_started")) continue;
            if (std.mem.eql(u8, method.string, "replay_ended")) break;
            if (count > 0) try writer.writeAll(",");
            try writer.writeAll(line);
            count += 1;
        }
        try writer.writeAll("]}");
    }
    try writer.writeAll("]}");
    return out.written();
}

/// Sends the requests of the script at `path` on one new connection and
/// returns each line that the connection carries, in order, as JSON lines
/// of the form `{"from":"ui"|"core","line":LINE}`. Each script line is a
/// request without an `id`, `{"until":METHOD}`, which waits for a message
/// with that method, or `{"idle":AGENT}`, which waits until a run of the
/// agent AGENT ends. `SESSION` in the script stands for the session id.
fn record(arena: Allocator, io: Io, dir: []const u8, path: []const u8) ![]const u8 {
    const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
    const script = try std.mem.replaceOwned(u8, arena, text, "SESSION", try sessionOf(arena, io, dir));
    const connection = try Connection.connect(arena, io, dir);
    defer connection.close(io);
    var out: Io.Writer.Allocating = .init(arena);
    var running: std.StringHashMapUnmanaged(bool) = .empty;
    var lines = std.mem.tokenizeScalar(u8, script, '\n');
    while (lines.next()) |line| {
        const step = std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch return error.InvalidRequest;
        if (step != .object or step.object.contains("id")) return error.InvalidRequest;
        if (step.object.get("until")) |until| {
            if (until != .string) return error.InvalidRequest;
            while (true) {
                const got = try readRecorded(arena, connection, &out, &running);
                if (methodOf(arena, got)) |method| if (std.mem.eql(u8, method, until.string)) break;
            }
            continue;
        }
        if (step.object.get("idle")) |agent| {
            if (agent != .string) return error.InvalidRequest;
            while (running.get(agent.string) != false) _ = try readRecorded(arena, connection, &out, &running);
            continue;
        }

        const id = connection.next_id;
        connection.next_id += 1;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const sent = try arena.print("{{\"id\":{d},{s}", .{ id, trimmed[1..] });
        try connection.writer.interface.print("{s}\n", .{sent});
        try connection.writer.interface.flush();
        try out.writer.print("{{\"from\":\"ui\",\"line\":{s}}}\n", .{sent});
        while (true) {
            const got = try readRecorded(arena, connection, &out, &running);
            const reply = std.json.parseFromSliceLeaky(Value, arena, got, .{}) catch continue;
            if (reply != .object) continue;
            const answered = reply.object.get("id") orelse continue;
            if (answered == .integer and answered.integer == id) break;
        }
    }

    return std.mem.trimEnd(u8, out.written(), "\n");
}

/// Reads a line, records it in `out`, and notes in `running` whether an
/// agent message reports its agent running.
fn readRecorded(
    arena: Allocator,
    connection: *Connection,
    out: *Io.Writer.Allocating,
    running: *std.StringHashMapUnmanaged(bool),
) ![]const u8 {
    const got = try connection.readLine(arena);
    try out.writer.print("{{\"from\":\"core\",\"line\":{s}}}\n", .{got});
    const method = methodOf(arena, got) orelse return got;
    if (!std.mem.eql(u8, method, "agent_started") and !std.mem.eql(u8, method, "agent_updated")) return got;
    const message = std.json.parseFromSliceLeaky(Value, arena, got, .{}) catch return got;
    const params = message.object.get("params") orelse return got;
    if (params != .object) return got;
    const metadata = params.object.get("agent") orelse return got;
    const run = params.object.get("state") orelse return got;
    if (metadata != .object or run != .object) return got;
    const id = metadata.object.get("id") orelse return got;
    if (id != .string) return got;
    const started = run.object.get("started_ms") orelse Value.null;
    try running.put(arena, id.string, started != .null);
    return got;
}

fn methodOf(arena: Allocator, line: []const u8) ?[]const u8 {
    const message = std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch return null;
    if (message != .object) return null;
    const method = message.object.get("method") orelse return null;
    return if (method == .string) method.string else null;
}

fn screen(
    arena: Allocator,
    io: Io,
    dir: []const u8,
    jig: []const u8,
    size: vaxis.Winsize,
    until: ?[]const u8,
) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const socket = try cwd.realPathFileAlloc(io, try socketPath(arena, io, dir), arena);
    const root = try cwd.realPathFileAlloc(io, dir, arena);
    const exe = try cwd.realPathFileAlloc(io, jig, arena);
    const env = try environment(arena, root);
    const address = try arena.print("unix://{s}", .{socket});
    var write_buffer: [4096]u8 = undefined;
    var terminal: vaxis.widgets.Terminal = try .init(io, std.heap.smp_allocator, &.{ exe, "attach", address }, &env, .{
        .scrollback_size = 0,
        .winsize = size,
        .initial_working_directory = try paths.join(arena, &.{ root, "work" }),
    }, &write_buffer);
    defer terminal.deinit();
    try terminal.spawn();

    const began = Io.Clock.awake.now(io);
    var changed: ?Io.Timestamp = null;
    while (true) {
        while (try terminal.tryEvent()) |event| switch (event) {
            .exited => return error.Exited,
            .redraw => {
                try terminal.back_mutex.lock(io);
                terminal.dirty = false;
                terminal.back_mutex.unlock(io);
                changed = Io.Clock.awake.now(io);
            },
            else => {},
        };
        if (changed) |at| {
            if (at.untilNow(io, .awake).nanoseconds > screen_quiet.nanoseconds) {
                const text = try render(arena, io, &terminal);
                const wanted = until orelse return text;
                if (std.mem.find(u8, text, wanted) != null) return text;
                changed = null;
            }
        }
        if (began.untilNow(io, .awake).nanoseconds > start_timeout.nanoseconds) return error.Timeout;
        try io.sleep(wait_step, .awake);
    }
}

fn render(arena: Allocator, io: Io, terminal: *vaxis.widgets.Terminal) ![]const u8 {
    try terminal.back_mutex.lock(io);
    defer terminal.back_mutex.unlock(io);
    const shown = terminal.back_screen;
    var out: Io.Writer.Allocating = .init(arena);
    var blank_rows: usize = 0;
    for (0..shown.height) |row| {
        var line: Io.Writer.Allocating = .init(arena);
        var col: usize = 0;
        while (col < shown.width) {
            const cell = shown.buf[row * shown.width + col];
            try line.writer.writeAll(if (cell.char.items.len == 0) " " else cell.char.items);
            col += @max(cell.width, 1);
        }
        const text = std.mem.trimEnd(u8, line.written(), " ");
        if (text.len == 0) {
            blank_rows += 1;
            continue;
        }
        try out.writer.splatByteAll('\n', blank_rows);
        blank_rows = 0;
        if (out.written().len > 0) try out.writer.writeByte('\n');
        try out.writer.writeAll(text);
    }
    return out.written();
}

fn trace(arena: Allocator, io: Io, dir: []const u8, request: []const u8) ![]const u8 {
    if (!driver_options.trace) return error.NotTraced;
    const session = try sessionOf(arena, io, dir);
    const cwd = Io.Dir.cwd();
    const pid_path = try paths.join(arena, &.{ dir, "tmp", "jig", session, "pid" });
    const pid = std.mem.trim(u8, try cwd.readFileAlloc(io, pid_path, arena, .limited(64)), " \n");
    const output = try paths.join(arena, &.{ try cwd.realPathFileAlloc(io, dir, arena), "trace.trace" });
    try cwd.deleteTree(io, output);

    var recorder = try std.process.spawn(io, .{
        .argv = &.{
            "xcrun",    "xctrace", "record",   "--template", "Time Profiler",
            "--attach", pid,       "--output", output,       "--no-prompt",
        },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var recording = true;
    defer if (recording) recorder.kill(io);
    var buffer: [4096]u8 = undefined;
    var reader = recorder.stdout.?.reader(io, &buffer);
    while (true) {
        const line = try reader.interface.takeDelimiter('\n') orelse return error.RecordingFailed;
        if (std.mem.find(u8, line, "Ctrl-C") != null) break;
    }

    const line = try send(arena, io, dir, request);
    const reply = try std.json.parseFromSliceLeaky(Value, arena, line, .{});
    const failed = reply.object.get("error");
    if (failed == null) try settle(arena, io, dir, .fromSeconds(10));
    try std.posix.kill(recorder.id.?, std.posix.SIG.INT);
    _ = reader.interface.discardRemaining() catch 0;
    const term = try recorder.wait(io);
    recording = false;
    if (!term.success()) return error.RecordingFailed;
    if (failed) |err| return replyError(err);

    const spans = try std.process.run(arena, io, .{
        .argv = &.{ "python3", driver_options.profile_script, "spans", output },
    });
    if (!spans.term.success()) return error.ProfileFailed;
    return std.mem.trimEnd(u8, spans.stdout, "\n");
}

fn parseSize(text: []const u8) ?vaxis.Winsize {
    const x = std.mem.findScalar(u8, text, 'x') orelse return null;
    const cols = std.fmt.parseInt(u16, text[0..x], 10) catch return null;
    const rows = std.fmt.parseInt(u16, text[x + 1 ..], 10) catch return null;
    if (cols == 0 or rows == 0) return null;
    return .{ .cols = cols, .rows = rows, .x_pixel = 0, .y_pixel = 0 };
}

fn stop(arena: Allocator, io: Io, dir: []const u8) !void {
    const session = try sessionOf(arena, io, dir);
    const path = try paths.join(arena, &.{ dir, "tmp", "jig", session });
    const connection = try Connection.open(arena, io, dir);
    _ = connection.call(arena, "\"method\":\"stop\"}") catch |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    };
    connection.close(io);

    const began = Io.Clock.awake.now(io);
    while (true) {
        Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        if (began.untilNow(io, .awake).nanoseconds > start_timeout.nanoseconds) return error.Timeout;
        try io.sleep(wait_step, .awake);
    }
}

fn sessionOf(arena: Allocator, io: Io, dir: []const u8) ![]const u8 {
    const path = try socketPath(arena, io, dir);
    return paths.basename(paths.dirname(path).?);
}

fn socketPath(arena: Allocator, io: Io, dir: []const u8) ![]const u8 {
    const sessions = try paths.join(arena, &.{ dir, "tmp", "jig" });
    var opened = Io.Dir.cwd().openDir(io, sessions, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return error.NotRunning,
        else => return err,
    };
    defer opened.close(io);
    var entries = opened.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const path = try paths.join(arena, &.{ sessions, entry.name, "sock" });
        Io.Dir.cwd().access(io, path, .{}) catch continue;
        return path;
    }
    return error.NotRunning;
}

fn replyError(err: Value) error{ RequestFailed, InvalidReply } {
    if (err != .object) return error.InvalidReply;
    const code = err.object.get("code") orelse return error.InvalidReply;
    if (code == .string) std.log.err("{s}", .{code.string});
    return error.RequestFailed;
}

const Connection = struct {
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    read_buffer: [1024 * 1024]u8,
    write_buffer: [4096]u8,
    next_id: u32,
    agents: []const Value,

    fn open(arena: Allocator, io: Io, dir: []const u8) !*Connection {
        const connection = try connect(arena, io, dir);
        errdefer connection.close(io);

        const attach = "\"method\":\"attach\",\"params\":{\"version\":1,\"name\":\"driver\"}}";
        const line = try connection.call(arena, attach);
        const reply = try std.json.parseFromSliceLeaky(Value, arena, line, .{});
        if (reply.object.get("error")) |err| return replyError(err);
        const result = reply.object.get("result") orelse return error.InvalidReply;
        const snapshot = result.object.get("snapshot") orelse return error.InvalidReply;
        const agents = snapshot.object.get("agents") orelse return error.InvalidReply;
        if (agents != .array) return error.InvalidReply;
        connection.agents = agents.array.items;
        return connection;
    }

    fn connect(arena: Allocator, io: Io, dir: []const u8) !*Connection {
        const path = try socketPath(arena, io, dir);
        const address = try Io.net.UnixAddress.init(path);
        const stream = address.connect(io) catch |err| switch (err) {
            error.FileNotFound, error.ConnectionRefused => return error.NotRunning,
            else => return err,
        };
        const connection = try arena.create(Connection);
        connection.* = .{
            .stream = stream,
            .reader = undefined,
            .writer = undefined,
            .read_buffer = undefined,
            .write_buffer = undefined,
            .next_id = 1,
            .agents = &.{},
        };
        connection.reader = stream.reader(io, &connection.read_buffer);
        connection.writer = stream.writer(io, &connection.write_buffer);
        return connection;
    }

    fn close(connection: *Connection, io: Io) void {
        connection.stream.close(io);
    }

    fn call(connection: *Connection, arena: Allocator, fields: []const u8) ![]const u8 {
        const id = connection.next_id;
        connection.next_id += 1;
        try connection.writer.interface.print("{{\"id\":{d},{s}\n", .{ id, fields });
        try connection.writer.interface.flush();
        while (true) {
            const line = try connection.readLine(arena);
            const reply = std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch continue;
            if (reply != .object) continue;
            const got = reply.object.get("id") orelse continue;
            if (got == .integer and got.integer == id) return line;
        }
    }

    fn readLine(connection: *Connection, arena: Allocator) ![]const u8 {
        const line = try connection.reader.interface.takeDelimiter('\n') orelse return error.EndOfStream;
        return arena.dupe(u8, line);
    }

    /// Whether no agent of the session runs or waits for an answer.
    fn idle(connection: *Connection, arena: Allocator) !bool {
        const reply = try std.json.parseFromSliceLeaky(
            Value,
            arena,
            try connection.call(arena, "\"method\":\"status\"}"),
            .{},
        );
        const result = reply.object.get("result") orelse return error.InvalidReply;
        const session = result.object.get("session") orelse return error.InvalidReply;
        const current = session.object.get("state") orelse return error.InvalidReply;
        if (current != .string) return error.InvalidReply;
        return std.mem.eql(u8, current.string, "idle") or std.mem.eql(u8, current.string, "failed");
    }
};

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(1);
}

const testing = std.testing;

test "a core is not ready while its socket refuses connections" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tmp/jig/session");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try paths.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "tmp", "jig", "session", "sock" });
    var server = try (try Io.net.UnixAddress.init(path)).listen(io, .{});
    server.deinit(io);
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try testing.expectError(error.Timeout, waitReady(arena, io, dir, .fromMilliseconds(100)));
}

test "a driven core answers requests, runs a prompt, shows its transcript and stops" {
    testing.log_level = .err;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var name: [8]u8 = undefined;
    io.random(&name);
    const dir = try arena.print("/tmp/driver-{x}", .{name});
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    try start(arena, io, dir, driver_options.jig_exe);
    var stopped = false;
    defer if (!stopped) stop(arena, io, dir) catch {};
    try testing.expectError(error.AlreadyRunning, start(arena, io, dir, driver_options.jig_exe));

    const status = try send(arena, io, dir, "{\"method\":\"status\"}");
    try testing.expect(std.mem.find(u8, status, "\"state\":\"idle\"") != null);
    try testing.expectError(error.InvalidRequest, send(arena, io, dir, "[]"));

    const session = try sessionOf(arena, io, dir);
    const submit = try arena.print(
        "{{\"method\":\"prompt_send\",\"params\":{{\"agent\":\"{s}\",\"text\":\"ping\"}}}}",
        .{session},
    );
    const accepted = try send(arena, io, dir, submit);
    try testing.expect(std.mem.find(u8, accepted, "\"error\"") == null);
    try settle(arena, io, dir, .fromSeconds(10));

    const transcript = try state(arena, io, dir);
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, transcript, .{});
    const agents = parsed.object.get("agents").?.array.items;
    try testing.expectEqual(1, agents.len);
    try testing.expect(agents[0].object.contains("state"));
    try testing.expectEqualStrings(session, agents[0].object.get("agent").?.object.get("id").?.string);
    try testing.expect(std.mem.find(u8, transcript, "\"text\":\"ping\"") != null);
    try testing.expect(std.mem.find(u8, transcript, "\"pong\"") != null);

    if (driver_options.trace) {
        const spans = try trace(arena, io, dir, submit);
        try testing.expect(std.mem.find(u8, spans, "wire.read") != null);
    } else {
        try testing.expectError(error.NotTraced, trace(arena, io, dir, submit));
    }

    const script = try paths.join(arena, &.{ dir, "script" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script, .data =
        \\{"method":"attach","params":{"version":1,"name":"recorder"}}
        \\{"method":"subscribe","params":{"agent":"SESSION"}}
        \\{"method":"prompt_send","params":{"agent":"SESSION","text":"ping"}}
        \\{"idle":"SESSION"}
    });
    const recorded = try record(arena, io, dir, script);
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    try testing.expectStringStartsWith(lines.first(), "{\"from\":\"ui\",\"line\":{\"id\":1,\"method\":\"attach\"");
    try testing.expect(std.mem.find(u8, recorded, "{\"from\":\"core\",\"line\":{\"id\":3,\"result\":null}}") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"method\":\"text_delta\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"params\":\"pong\"") != null);
    try testing.expect(std.mem.endsWith(u8, recorded, "}}") and std.mem.find(u8, lines.rest(), "\"ended\":{") != null);

    const shown = try screen(arena, io, dir, driver_options.jig_exe, parseSize("60x20").?, "pong");
    try testing.expect(std.mem.find(u8, shown, "ping") != null);
    try testing.expect(std.mem.find(u8, shown, "pong") != null);

    try stop(arena, io, dir);
    stopped = true;
    try testing.expectError(error.NotRunning, send(arena, io, dir, "{\"method\":\"status\"}"));
}
