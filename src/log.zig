//! Runtime-filtered structured `std.log` sink.
//!
//! Writes single-line UTC-timestamped entries to standard error, which
//! `jig serve --log-file` redirects to the core log file. Starts at `.err`
//! so errors and allocator leak reports are never silently dropped unless
//! `JIG_LOG=off` is set.

const std = @import("std");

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

var current_level: std.atomic.Value(u8) = .init(@backingInt(Level.err));

pub fn setLevel(level: Level) void {
    current_level.store(@backingInt(level), .release);
}

pub fn getLevel() Level {
    return @fromBackingInt(@intCast(current_level.load(.acquire)));
}

pub fn enabled(level: std.log.Level) bool {
    return @backingInt(Level.fromStd(level)) <= current_level.load(.acquire);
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
    if (environ.get("JIG_LOG")) |raw| {
        if (Level.parse(std.mem.trim(u8, raw, &std.ascii.whitespace))) |parsed| {
            setLevel(parsed);
            return;
        }
    }
    setLevel(if (has_log_file) .info else .err);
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
    const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
    var buffer: [512]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    // ziglint-ignore: Z026
    formatLine(&stderr.file_writer.interface, now_ms, level, scope, fmt, args) catch {};
}

/// Writes one structured log line with a UTC millisecond timestamp.
pub fn formatLine(
    writer: *std.Io.Writer,
    epoch_ms: i64,
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) std.Io.Writer.Error!void {
    try formatTimestamp(writer, epoch_ms);
    try writer.writeAll(" ");
    try writer.writeAll(levelText(level));
    if (scope != .default) {
        try writer.print(" {t}", .{scope});
    }
    try writer.writeAll(": ");
    try writer.print(fmt, args);
    try writer.writeAll("\n");
}

pub fn formatTimestamp(writer: *std.Io.Writer, epoch_ms: i64) std.Io.Writer.Error!void {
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

test "formatLine formats UTC timestamps, levels, and scopes" {
    var buf: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);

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
