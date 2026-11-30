//! Calendar dates and clock times of Unix times.

const std = @import("std");
const builtin = @import("builtin");

pub const Time = struct {
    year: u16,
    /// 1 to 12.
    month: u8,
    /// 1 to 31.
    day: u8,
    hour: u8,
    minute: u8,

    pub fn sameDay(self: Time, other: Time) bool {
        return self.year == other.year and self.month == other.month and self.day == other.day;
    }
};

/// Converts Unix milliseconds to a calendar date and clock time.
pub const Zone = *const fn (ms: i64) Time;

/// The date and time in the local time zone. UTC where the C library does
/// not give one.
pub fn local(ms: i64) Time {
    if (comptime !has_localtime) return utc(ms);
    const seconds: c_long = @intCast(@divFloor(ms, std.time.ms_per_s));
    var tm: Tm = undefined;
    if (localtime_r(&seconds, &tm) == null) return utc(ms);
    return .{
        .year = @intCast(std.math.clamp(tm.year + 1900, 0, std.math.maxInt(u16))),
        .month = @intCast(tm.mon + 1),
        .day = @intCast(tm.mday),
        .hour = @intCast(tm.hour),
        .minute = @intCast(tm.min),
    };
}

/// The date and time in UTC.
pub fn utc(ms: i64) Time {
    const seconds: u64 = @intCast(@max(@divFloor(ms, std.time.ms_per_s), 0));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();
    return .{
        .year = year_day.year,
        .month = month_day.month.numeric(),
        .day = month_day.day_index + 1,
        .hour = day_seconds.getHoursIntoDay(),
        .minute = day_seconds.getMinutesIntoHour(),
    };
}

const has_localtime = builtin.link_libc and builtin.os.tag != .windows;

/// The fields of `struct tm` on the C libraries of macOS, the BSDs, glibc
/// and musl.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(time: *const c_long, result: *Tm) ?*Tm;

const testing = std.testing;

test "a UTC time has its calendar date and clock time" {
    try testing.expectEqual(Time{ .year = 1970, .month = 1, .day = 1, .hour = 0, .minute = 0 }, utc(0));
    // 2026-11-30T14:20:59Z
    try testing.expectEqual(
        Time{ .year = 2026, .month = 11, .day = 30, .hour = 14, .minute = 20 },
        utc(1_796_048_459_000),
    );
}

test "a local time is a valid date and time" {
    const time = local(1_796_048_459_000);
    try testing.expect(time.year >= 2026 and time.year <= 2026 + 1);
    try testing.expect(time.month >= 1 and time.month <= 12);
    try testing.expect(time.day >= 1 and time.day <= 31);
    try testing.expect(time.hour < 24 and time.minute < 60);
}
