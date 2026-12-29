//! Runtime-filtered structured `std.log` sink.
//!
//! Writes single-line UTC-timestamped entries to the persistent log file
//! (`$XDG_STATE_HOME/jig/jig.log` by default) and, according to the configured
//! stderr mode, to standard error. Starts at `.err` with stderr `.errors_only`
//! so errors and allocator leak reports are never silently dropped unless
//! `JIG_LOG=off` is set.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const helpers = @import("../testing.zig");
const Locked = @import("locked.zig").Locked;

/// Maximum log file size in bytes before startup rotation moves it to `.1`.
pub const max_file_bytes: u64 = 10 * 1024 * 1024;

pub const Level = enum(u8) {
    off = 0,
    err = 1,
    warn = 2,
    info = 3,
    debug = 4,

    pub fn parse(text: []const u8) ?Level {
        if (std.ascii.eqlIgnoreCase(text, "off") or std.ascii.eqlIgnoreCase(text, "none")) return .off;
        if (std.ascii.eqlIgnoreCase(text, "err") or std.ascii.eqlIgnoreCase(text, "error")) return .err;
        if (std.ascii.eqlIgnoreCase(text, "warn") or std.ascii.eqlIgnoreCase(text, "warning")) return .warn;
        if (std.ascii.eqlIgnoreCase(text, "info")) return .info;
        if (std.ascii.eqlIgnoreCase(text, "debug")) return .debug;
        return null;
    }

    fn fromStd(level: std.log.Level) Level {
        return switch (level) {
            .err => .err,
            .warn => .warn,
            .info => .info,
            .debug => .debug,
        };
    }
};

pub const StderrMode = enum(u8) {
    off = 0,
    errors_only = 1,
    all = 2,
};

pub const ProcessOptions = struct {
    role: []const u8,
    /// The process writes its log to another file too, so that the level is
    /// `.info` without the persistent one.
    has_log_file: bool = false,
    stderr_mode: StderrMode = .errors_only,
};

var current_level: std.atomic.Value(u8) = .init(@backingInt(Level.err));
var stderr_mode: std.atomic.Value(u8) = .init(@backingInt(StderrMode.errors_only));

const FileSink = struct {
    file: ?Io.File = null,
    context_buf: [96]u8 = undefined,
    context_len: usize = 0,
};

var file_sink: Locked(FileSink) = .init(.{});

pub fn setLevel(level: Level) void {
    current_level.store(@backingInt(level), .release);
}

pub fn getLevel() Level {
    return @fromBackingInt(@intCast(current_level.load(.acquire)));
}

pub fn enabled(level: std.log.Level) bool {
    return @backingInt(Level.fromStd(level)) <= current_level.load(.acquire);
}

pub fn setStderrMode(mode: StderrMode) void {
    stderr_mode.store(@backingInt(mode), .release);
}

pub fn getStderrMode() StderrMode {
    return @fromBackingInt(@intCast(stderr_mode.load(.acquire)));
}

fn stderrEnabled(level: std.log.Level) bool {
    return switch (getStderrMode()) {
        .off => false,
        .errors_only => level == .err,
        .all => true,
    };
}

/// Returns the default persistent log file path (`$XDG_STATE_HOME/jig/jig.log`
/// or `$HOME/.local/state/jig/jig.log`).
pub fn defaultPath(arena: Allocator, environ: *const std.process.Environ.Map) error{ OutOfMemory, NoHome }![]const u8 {
    if (environ.get("XDG_STATE_HOME")) |state| if (state.len > 0) {
        return Io.Dir.path.join(arena, &.{ state, "jig", "jig.log" });
    };
    const home = environ.get("HOME") orelse return error.NoHome;
    return Io.Dir.path.join(arena, &.{ home, ".local", "state", "jig", "jig.log" });
}

/// Opens `path` for atomic appending, rotating to `<path>.1` when its size
/// meets or exceeds `max_bytes`. Keeps the file open until `closeFile` or
/// process exit so `SafeAllocator` leak reports after `main` are captured.
pub fn openFile(io: Io, path: []const u8, max_bytes: u64) !void {
    const cwd: Io.Dir = .cwd();
    if (Io.Dir.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            _ = try cwd.createDirPathStatus(io, parent, .fromMode(0o700));
        }
    }
    rotateIfLarge(io, cwd, path, max_bytes);

    const file = try cwd.createFile(io, path, .{
        .truncate = false,
        .permissions = .fromMode(0o600),
    });
    enableAppend(file.handle);

    const guard = file_sink.lock(io);
    defer guard.unlock(io);
    if (guard.value.file) |prev| prev.close(io);
    guard.value.file = file;
}

/// The path of the log of the session `id` in the directory `dir`.
pub fn sessionPath(arena: Allocator, dir: []const u8, id: []const u8) ![]const u8 {
    return arena.print("{s}/{s}.log", .{ dir, id });
}

/// Closes the persistent log file if one is open.
pub fn closeFile(io: Io) void {
    const guard = file_sink.lock(io);
    defer guard.unlock(io);
    if (guard.value.file) |prev| {
        prev.close(io);
        guard.value.file = null;
    }
}

/// Sets the per-process context label included in log entries (`[role pid=N]`
/// or `[role pid=N session=ID]`).
pub fn setContext(io: Io, role: []const u8, session_id: []const u8) void {
    const pid = std.c.getpid();
    const guard = file_sink.lock(io);
    defer guard.unlock(io);
    const written = if (session_id.len > 0)
        std.mem.print(&guard.value.context_buf, "{s} pid={d} session={s}", .{ role, pid, session_id })
    else
        std.mem.print(&guard.value.context_buf, "{s} pid={d}", .{ role, pid });
    if (written) |slice| {
        guard.value.context_len = slice.len;
    } else |_| {
        guard.value.context_len = 0;
    }
}

/// Clears the per-process context label.
pub fn clearContext(io: Io) void {
    const guard = file_sink.lock(io);
    defer guard.unlock(io);
    guard.value.context_len = 0;
}

/// Returns a scoped logger that checks the runtime log level before forwarding
/// to `std.log.scoped(scope)`.
pub fn Scoped(comptime scope: @EnumLiteral()) type {
    const inner = std.log.scoped(scope);
    return struct {
        pub fn err(comptime fmt: []const u8, args: anytype) void {
            if (!enabled(.err)) return;
            inner.err(fmt, args);
        }

        pub fn warn(comptime fmt: []const u8, args: anytype) void {
            if (!enabled(.warn)) return;
            inner.warn(fmt, args);
        }

        pub fn info(comptime fmt: []const u8, args: anytype) void {
            if (!enabled(.info)) return;
            inner.info(fmt, args);
        }

        pub fn debug(comptime fmt: []const u8, args: anytype) void {
            if (!enabled(.debug)) return;
            inner.debug(fmt, args);
        }
    };
}

/// Sets the core log level from `JIG_LOG` when valid. Otherwise uses `.info`
/// with a log file and `.err` without one.
pub fn configureCore(environ: *const std.process.Environ.Map, has_log_file: bool) void {
    if (parseEnvLevel(environ)) |parsed| {
        setLevel(parsed);
        return;
    }
    setLevel(if (has_log_file) .info else .err);
}

/// Configures persistent file logging, context label, log level, and stderr
/// forwarding for a jig process.
pub fn configureProcess(
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    options: ProcessOptions,
) void {
    setContext(io, options.role, "");
    const env_level = parseEnvLevel(environ);
    if (env_level == .off) {
        setLevel(.off);
        setStderrMode(.off);
        return;
    }

    var persistent_open = false;
    if (defaultPath(arena, environ)) |path| {
        if (openFile(io, path, max_file_bytes)) |_| {
            persistent_open = true;
        } else |_| {}
    } else |_| {}

    const has_log_file = persistent_open or options.has_log_file;
    setLevel(env_level orelse if (has_log_file) .info else .err);
    setStderrMode(options.stderr_mode);
}

/// Appends one structured entry only to the persistent log file when open.
/// Useful for fatal errors already printed directly to stderr.
pub fn writeFileOnly(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    if (!enabled(level)) return;
    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    const now_ms = Io.Clock.real.now(io).toMilliseconds();
    writeToFile(level, scope, fmt, io, now_ms, args);
}

pub fn write(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    if (!enabled(level)) return;
    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    const now_ms = Io.Clock.real.now(io).toMilliseconds();

    writeToFile(level, scope, fmt, io, now_ms, args);

    if (stderrEnabled(level)) {
        var buffer: [512]u8 = undefined;
        const stderr = std.debug.lockStderr(&buffer);
        defer std.debug.unlockStderr();
        // ziglint-ignore: Z026
        formatLine(&stderr.file_writer.interface, now_ms, level, scope, fmt, args) catch {};
    }
}

/// Writes one structured log line with a UTC millisecond timestamp.
pub fn formatLine(
    writer: *Io.Writer,
    epoch_ms: i64,
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) Io.Writer.Error!void {
    return formatLineWithContext(writer, epoch_ms, "", level, scope, fmt, args);
}

/// Writes one structured log line with an optional bracketed context label.
pub fn formatLineWithContext(
    writer: *Io.Writer,
    epoch_ms: i64,
    context: []const u8,
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) Io.Writer.Error!void {
    try formatTimestamp(writer, epoch_ms);
    try writer.writeAll(" ");
    try writer.writeAll(levelText(level));
    if (context.len > 0) {
        try writer.writeAll(" [");
        try writer.writeAll(context);
        try writer.writeAll("]");
    }
    if (scope != .default) {
        try writer.print(" {t}", .{scope});
    }
    try writer.writeAll(": ");
    try writer.print(fmt, args);
    try writer.writeAll("\n");
}

pub fn formatTimestamp(writer: *Io.Writer, epoch_ms: i64) Io.Writer.Error!void {
    const clamped: u64 = if (epoch_ms < 0) 0 else @intCast(epoch_ms);
    const secs = clamped / std.time.ms_per_s;
    const millis = clamped % std.time.ms_per_s;
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = es.getDaySeconds();
    try writer.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        millis,
    });
}

fn parseEnvLevel(environ: *const std.process.Environ.Map) ?Level {
    const raw = environ.get("JIG_LOG") orelse return null;
    return Level.parse(std.mem.trim(u8, raw, &std.ascii.whitespace));
}

fn writeToFile(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    io: Io,
    now_ms: i64,
    args: anytype,
) void {
    const guard = file_sink.lock(io);
    defer guard.unlock(io);
    if (guard.value.file) |file| {
        const ctx = guard.value.context_buf[0..guard.value.context_len];
        var buffer: [512]u8 = undefined;
        var writer = file.writerStreaming(io, &buffer);
        // ziglint-ignore: Z026
        formatLineWithContext(&writer.interface, now_ms, ctx, level, scope, fmt, args) catch {};
        // ziglint-ignore: Z026
        writer.interface.flush() catch {};
    }
}

fn rotateIfLarge(io: Io, cwd: Io.Dir, path: []const u8, max_bytes: u64) void {
    if (max_bytes == 0) return;
    const stat = cwd.statFile(io, path, .{}) catch return;
    if (stat.size < max_bytes) return;
    var backup_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const backup = std.mem.print(&backup_buf, "{s}.1", .{path}) catch return;
    // ziglint-ignore: Z026
    cwd.rename(path, cwd, backup, io) catch {};
}

/// Makes each write to `handle` go to the end of the file.
pub fn enableAppend(handle: std.posix.fd_t) void {
    const flags = std.c.fcntl(handle, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return;
    const append_bit: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .APPEND = true })));
    _ = std.c.fcntl(handle, std.c.F.SETFL, flags | append_bit);
}

fn levelText(comptime level: std.log.Level) []const u8 {
    return switch (level) {
        .err => "err",
        .warn => "warn",
        .info => "info",
        .debug => "debug",
    };
}

const testing = std.testing;

test "Level.parse accepts level names case-insensitively and rejects unknown values" {
    try testing.expectEqual(Level.off, Level.parse("off").?);
    try testing.expectEqual(Level.off, Level.parse("NONE").?);
    try testing.expectEqual(Level.err, Level.parse("err").?);
    try testing.expectEqual(Level.err, Level.parse("ERROR").?);
    try testing.expectEqual(Level.warn, Level.parse("warn").?);
    try testing.expectEqual(Level.warn, Level.parse("Warning").?);
    try testing.expectEqual(Level.info, Level.parse("info").?);
    try testing.expectEqual(Level.debug, Level.parse("DEBUG").?);
    try testing.expectEqual(@as(?Level, null), Level.parse("trace"));
    try testing.expectEqual(@as(?Level, null), Level.parse(""));
}

test "formatLine formats UTC timestamps, levels, scopes, and context" {
    var buf: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);

    try formatLine(&writer, 0, .info, .default, "ready", .{});
    try testing.expectEqualStrings("1970-01-01T00:00:00.000Z info: ready\n", writer.buffered());

    writer = .fixed(&buf);
    try formatLine(&writer, -50, .err, .http, "code={d}", .{502});
    try testing.expectEqualStrings("1970-01-01T00:00:00.000Z err http: code=502\n", writer.buffered());

    // 2026-11-30T19:11:42.823Z
    const ts_ms: i64 = 1796065902823;
    writer = .fixed(&buf);
    try formatLine(&writer, ts_ms, .warn, .session, "attempt={d}/{d}", .{ 1, 3 });
    try testing.expectEqualStrings(
        "2026-11-30T19:11:42.823Z warn session: attempt=1/3\n",
        writer.buffered(),
    );

    writer = .fixed(&buf);
    try formatLineWithContext(&writer, 0, "core pid=42 session=s1", .info, .http, "ok", .{});
    try testing.expectEqualStrings(
        "1970-01-01T00:00:00.000Z info [core pid=42 session=s1] http: ok\n",
        writer.buffered(),
    );
}

test "configureCore chooses level from JIG_LOG and log file presence" {
    const saved = getLevel();
    defer setLevel(saved);

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();

    configureCore(&env, false);
    try testing.expectEqual(Level.err, getLevel());
    try testing.expect(enabled(.err));
    try testing.expect(!enabled(.warn));

    configureCore(&env, true);
    try testing.expectEqual(Level.info, getLevel());
    try testing.expect(enabled(.info));
    try testing.expect(!enabled(.debug));

    try env.put("JIG_LOG", " debug ");
    configureCore(&env, false);
    try testing.expectEqual(Level.debug, getLevel());
    try testing.expect(enabled(.debug));

    try env.put("JIG_LOG", "off");
    configureCore(&env, true);
    try testing.expectEqual(Level.off, getLevel());

    try env.put("JIG_LOG", "bogus");
    configureCore(&env, true);
    try testing.expectEqual(Level.info, getLevel());
}

test "defaultPath resolves under XDG_STATE_HOME or HOME" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();

    try testing.expectError(error.NoHome, defaultPath(arena, &env));

    try env.put("HOME", "/tmp/home");
    try testing.expectEqualStrings("/tmp/home/.local/state/jig/jig.log", try defaultPath(arena, &env));

    try env.put("XDG_STATE_HOME", "/tmp/state");
    try testing.expectEqualStrings("/tmp/state/jig/jig.log", try defaultPath(arena, &env));
}

test "openFile appends across opens and rotates to .1 when over limit" {
    const saved_level = getLevel();
    const saved_stderr = getStderrMode();
    defer {
        closeFile(testing.io);
        clearContext(testing.io);
        setLevel(saved_level);
        setStderrMode(saved_stderr);
    }

    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = try Io.Dir.path.join(arena, &.{ tmp.path(), "state", "jig", "jig.log" });
    setLevel(.info);
    setStderrMode(.off);
    setContext(testing.io, "core", "sess-1");

    try openFile(testing.io, path, 4096);
    write(.info, .http, "first", .{});
    closeFile(testing.io);

    try openFile(testing.io, path, 4096);
    write(.warn, .session, "second", .{});
    closeFile(testing.io);

    const both = try Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, both, "session=sess-1] http: first\n") != null);
    try testing.expect(std.mem.find(u8, both, "session=sess-1] session: second\n") != null);

    // Reopening with a small limit rotates the existing file to jig.log.1.
    try openFile(testing.io, path, 10);
    write(.info, .default, "after-rotate", .{});
    closeFile(testing.io);

    const rotated_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "state", "jig", "jig.log.1" });
    const rotated = try Io.Dir.cwd().readFileAlloc(testing.io, rotated_path, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, rotated, "first\n") != null);
    try testing.expect(std.mem.find(u8, rotated, "second\n") != null);

    const fresh = try Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, fresh, "after-rotate\n") != null);
    try testing.expect(std.mem.find(u8, fresh, "first\n") == null);
}

test "configureProcess opens default log file and honors stderr mode and JIG_LOG=off" {
    const saved_level = getLevel();
    const saved_stderr = getStderrMode();
    defer {
        closeFile(testing.io);
        clearContext(testing.io);
        setLevel(saved_level);
        setStderrMode(saved_stderr);
    }

    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try tmp.env(arena);
    defer env.deinit();

    configureProcess(arena, testing.io, &env, .{ .role = "tui", .stderr_mode = .off });
    try testing.expectEqual(Level.info, getLevel());
    try testing.expectEqual(StderrMode.off, getStderrMode());
    write(.info, .default, "tui-started", .{});
    closeFile(testing.io);

    const path = try defaultPath(arena, &env);
    const content = try Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, content, "[tui pid=") != null);
    try testing.expect(std.mem.find(u8, content, "tui-started\n") != null);

    try env.put("JIG_LOG", "off");
    configureProcess(arena, testing.io, &env, .{ .role = "core" });
    try testing.expectEqual(Level.off, getLevel());
    try testing.expectEqual(StderrMode.off, getStderrMode());
}
