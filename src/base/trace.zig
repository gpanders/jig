//! Marks spans of work for a profiler. A build with `-Dtrace` emits them as
//! signposts of the subsystem `dev.jig` in the Points of Interest category,
//! which Instruments shows on its timeline. Without `-Dtrace`, each function
//! is empty and inline, so the build holds no trace code.
//!
//! ```
//! const span = trace.begin("tui.draw");
//! defer span.end();
//! ```

const std = @import("std");
const builtin = @import("builtin");

/// Whether this build emits signposts.
pub const enabled = @import("build_options").trace;

comptime {
    if (enabled and !builtin.os.tag.isDarwin()) {
        @compileError("-Dtrace works only on macOS");
    }
}

const Impl = if (enabled) Signposts else Off;

/// A span of work that has begun.
pub const Span = Impl.Span;

/// Prepares tracing. Call it once, before any other function here.
pub const init = Impl.init;

/// Begins a span named `name`. End it with `Span.end`.
pub const begin = Impl.begin;

/// Begins a span named `name` with text, such as a callback's file and line.
/// End it with `Span.end`.
pub const beginWith = Impl.beginWith;

/// Marks one moment named `name`.
pub const mark = Impl.mark;

/// Marks one moment named `name` with a number, such as a size in bytes.
/// The number is computed even in a build without `-Dtrace`, so pass one
/// that is cheap to compute.
pub const count = Impl.count;

const Off = struct {
    pub const Span = struct {
        pub inline fn end(_: Off.Span) void {}
    };

    inline fn init() void {}

    inline fn begin(comptime _: [:0]const u8) Off.Span {
        return .{};
    }

    inline fn beginWith(comptime _: [:0]const u8, _: []const u8) Off.Span {
        return .{};
    }

    inline fn mark(comptime _: [:0]const u8) void {}

    inline fn count(comptime _: [:0]const u8, _: u64) void {}
};

const Signposts = struct {
    const c = std.c;

    const Kind = enum(u8) { event = 0, begin = 1, end = 2 };

    /// `std.c.os_signpost_id_t` does not compile.
    const Id = enum(u64) { none = 0, _ };

    extern "c" fn os_signpost_id_generate(log: c.os_log_t) Id;

    extern "c" fn _os_signpost_emit_with_name_impl(
        image: *anyopaque,
        log: c.os_log_t,
        kind: Kind,
        id: Id,
        name: [*:0]const u8,
        format: [*:0]const u8,
        buffer: [*]const u8,
        size: u32,
    ) void;

    var initialized: bool = false;
    var log: c.os_log_t = undefined;
    /// Where the program's image starts. The system finds the names and
    /// formats from it. `__dso_handle` has the wrong address in Zig, so
    /// `dladdr` provides it.
    var image: *anyopaque = undefined;

    /// No arguments: a summary byte and a count of zero.
    const no_arguments = [_]u8{ 0, 0 };

    pub const Span = struct {
        name: [*:0]const u8,
        id: Id,

        pub fn end(self: Signposts.Span) void {
            if (self.id == .none) {
                return;
            }
            emit(.end, self.id, self.name, "", &no_arguments);
        }
    };

    fn init() void {
        var info: c.dl_info = undefined;
        if (c.dladdr(@ptrCast(&Signposts.init), &info) == 0) {
            @panic("dladdr found no image");
        }
        image = info.fbase;
        log = c.os_log_create("dev.jig", "PointsOfInterest");
        initialized = true;
    }

    fn begin(comptime name: [:0]const u8) Signposts.Span {
        return start(name, "", &no_arguments);
    }

    fn beginWith(comptime name: [:0]const u8, text: []const u8) Signposts.Span {
        return start(name, "%{public}.*s", &textArguments(text));
    }

    fn start(name: [:0]const u8, comptime format: [:0]const u8, arguments: []const u8) Signposts.Span {
        std.debug.assert(initialized);
        if (!c.os_signpost_enabled(log)) {
            return .{ .name = name, .id = .none };
        }
        const id = os_signpost_id_generate(log);
        emit(.begin, id, name, format, arguments);
        return .{ .name = name, .id = id };
    }

    /// The arguments of `%{public}.*s` as clang lays them out: a summary byte,
    /// two arguments, a length of 4 bytes, then a public string's address.
    fn textArguments(text: []const u8) [18]u8 {
        const len: c_int = std.math.lossyCast(c_int, text.len);
        return [_]u8{ 2, 2, 0x10, @sizeOf(c_int) } ++ std.mem.toBytes(len) ++
            [_]u8{ 0x22, @sizeOf(usize) } ++ std.mem.toBytes(@intFromPtr(text.ptr));
    }

    fn mark(comptime name: [:0]const u8) void {
        std.debug.assert(initialized);
        if (!c.os_signpost_enabled(log)) {
            return;
        }
        emit(.event, os_signpost_id_generate(log), name, "", &no_arguments);
    }

    fn count(comptime name: [:0]const u8, value: u64) void {
        std.debug.assert(initialized);
        if (!c.os_signpost_enabled(log)) {
            return;
        }
        // As clang lays out `%llu`: a summary byte, one argument, then a
        // scalar of 8 bytes.
        const arguments = [_]u8{ 0, 1, 0, 8 } ++ std.mem.toBytes(value);
        emit(.event, os_signpost_id_generate(log), name, "%llu", &arguments);
    }

    fn emit(
        kind: Kind,
        id: Id,
        name: [*:0]const u8,
        comptime format: [:0]const u8,
        arguments: []const u8,
    ) void {
        const size: u32 = @intCast(arguments.len);
        _os_signpost_emit_with_name_impl(image, log, kind, id, name, format, arguments.ptr, size);
    }
};

test "a build without -Dtrace keeps no state for a span" {
    try std.testing.expectEqual(0, @sizeOf(Off.Span));
}

test "signposts can be emitted" {
    if (!builtin.os.tag.isDarwin()) {
        return error.SkipZigTest;
    }
    Signposts.init();
    const span = Signposts.begin("trace.test");
    Signposts.mark("trace.mark");
    Signposts.count("trace.count", 42);
    const described = Signposts.beginWith("trace.text", "init.lua:1");
    described.end();
    span.end();
}
