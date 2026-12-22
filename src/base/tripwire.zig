//! Fault injection for testing `errdefer` and error recovery paths.
//!
//! Based on Mitchell Hashimoto's Tripwire (MIT, from Ghostty). Outside unit
//! tests (`builtin.is_test == false`), checks inline to a no-op and module
//! state is omitted from the binary.
//!
//! Define one `tripwire.Module` per fallible function under test with a
//! curated `FailPoint` enum and an explicit error set, then place
//! `try tw.check(.point)` directly before operations whose preceding
//! `errdefer` cleanup needs coverage. In tests, pair `defer tw.reset();` with
//! `try tw.end(.reset);` so armed points never leak into later tests and every
//! armed point is verified to have fired.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const builtin = @import("builtin");

/// Builds a fault-injection module for a single function's failure points.
///
/// `P` is an enum of named failure points. `E` is an error set, an error union
/// type, a function type, or a function value whose return type is an error
/// union. Avoid passing a function with an inferred error set when that
/// function calls `check` on the resulting module; pass an explicit error set
/// or `anyerror` (paired with `checkConstrained`) instead.
pub fn Module(
    comptime P: type,
    comptime E: anytype,
) type {
    return struct {
        /// Failure points defined for this module.
        pub const FailPoint = P;

        /// Error set that failure points in this module can return.
        pub const Error = ResolveErrorSet(E);

        /// Whether fault injection is active in this build.
        pub const enabled = builtin.is_test;

        comptime {
            assert(@typeInfo(FailPoint) == .@"enum");
            assert(@typeInfo(Error) == .error_set);
        }

        const Entry = struct {
            err: Error,
            reached: usize = 0,
            min: usize = 0,
            tripped: bool = false,
        };

        var mutex: std.atomic.Mutex = .unlocked;
        var entries: std.EnumMap(FailPoint, Entry) = .{};

        fn lock() void {
            while (!mutex.tryLock()) std.atomic.spinLoopHint();
        }

        /// Injects the configured error for `point`, if armed and its `min`
        /// threshold has been exceeded. Compiles to nothing outside tests.
        pub fn check(point: FailPoint) callconv(callingConvention()) Error!void {
            if (comptime !enabled) return;
            return checkConstrained(point, Error);
        }

        /// Like `check`, narrowing the returned error union to
        /// `ConstrainedError`. The configured error must belong to
        /// `ConstrainedError`.
        pub fn checkConstrained(
            point: FailPoint,
            comptime ConstrainedError: type,
        ) callconv(callingConvention()) ConstrainedError!void {
            if (comptime !enabled) return;
            lock();
            const fired: ?Error = blk: {
                defer mutex.unlock();
                const entry = entries.getPtr(point) orelse break :blk null;
                entry.reached += 1;
                if (entry.reached <= entry.min) break :blk null;
                entry.tripped = true;
                break :blk entry.err;
            };
            if (fired) |err| {
                @branchHint(.cold);
                return if (ConstrainedError == Error) err else @errorCast(err);
            }
        }

        /// Arms `point` to fail with `err` on every call.
        pub fn errorAlways(point: FailPoint, err: Error) void {
            errorAfter(point, err, 0);
        }

        /// Arms `point` to fail with `err` after `min` successful calls.
        /// Passing `0` fails on the first call, matching `errorAlways`.
        pub fn errorAfter(point: FailPoint, err: Error, min: usize) void {
            if (comptime !enabled) return;
            lock();
            defer mutex.unlock();
            entries.put(point, .{ .err = err, .min = min });
        }

        /// Verifies that every armed point tripped at least once. Applies
        /// `reset_mode` before returning, even on `error.UntrippedError`.
        pub fn end(reset_mode: enum { reset, retain }) error{UntrippedError}!void {
            if (comptime !enabled) return;
            lock();
            var untripped = false;
            var it = entries.iterator();
            while (it.next()) |kv| {
                if (!kv.value.tripped) untripped = true;
            }
            switch (reset_mode) {
                .reset => entries = .{},
                .retain => {},
            }
            mutex.unlock();
            if (untripped) return error.UntrippedError;
        }

        /// Clears all armed points without checking whether they tripped.
        pub fn reset() void {
            if (comptime !enabled) return;
            lock();
            defer mutex.unlock();
            entries = .{};
        }

        fn callingConvention() std.lang.CallingConvention {
            return if (!enabled) .@"inline" else .auto;
        }
    };
}

fn ResolveErrorSet(comptime E: anytype) type {
    const T = if (@TypeOf(E) == type) E else @TypeOf(E);
    return switch (@typeInfo(T)) {
        .error_set => E,
        .error_union => |info| info.error_set,
        .@"fn" => |info| @typeInfo(info.return_type.?).error_union.error_set,
        else => @compileError("tripwire error parameter must be an error set, error union, or function"),
    };
}

test "tripwire: pass-through, errorAlways, and reset" {
    const tw = Module(enum { read, write }, anyerror);
    defer tw.reset();

    try tw.end(.reset);
    try tw.check(.read);

    tw.errorAlways(.read, error.OutOfMemory);
    try testing.expectError(error.OutOfMemory, tw.check(.read));
    try testing.expectError(error.OutOfMemory, tw.check(.read));
    try tw.end(.reset);
    try tw.check(.read);
}

test "tripwire: resolves error set from function and narrows with checkConstrained" {
    const Fn = struct {
        fn run() error{ Foo, Bar }!void {
            return error.Foo;
        }
    };
    const from_fn = Module(enum { step }, Fn.run);
    defer from_fn.reset();
    from_fn.errorAlways(.step, error.Foo);
    try testing.expectError(error.Foo, from_fn.check(.step));
    try from_fn.end(.reset);

    const wide = Module(enum { step }, anyerror);
    defer wide.reset();
    wide.errorAlways(.step, error.OutOfMemory);
    const narrowed: error{OutOfMemory}!void = wide.checkConstrained(.step, error{OutOfMemory});
    try testing.expectError(error.OutOfMemory, narrowed);
    try wide.end(.reset);
}

test "tripwire: errorAfter trips on call min+1 and flags untripped points" {
    const tw = Module(enum { read }, error{OutOfMemory});
    defer tw.reset();

    tw.errorAfter(.read, error.OutOfMemory, 2);
    try tw.check(.read);
    try tw.check(.read);
    try testing.expectError(error.OutOfMemory, tw.check(.read));
    try tw.end(.reset);

    tw.errorAfter(.read, error.OutOfMemory, 2);
    try tw.check(.read);
    try testing.expectError(error.UntrippedError, tw.end(.reset));
    try tw.check(.read);
}

test "tripwire: concurrent checks are race-free" {
    const io = testing.io;
    const tw = Module(enum { step }, error{OutOfMemory});
    defer tw.reset();
    tw.errorAfter(.step, error.OutOfMemory, 8);

    const Worker = struct {
        fn run() void {
            for (0..16) |_| {
                tw.check(.step) catch {}; // ziglint-ignore: Z026
            }
        }
    };
    var a = try io.concurrent(Worker.run, .{});
    defer a.cancel(io);
    var b = try io.concurrent(Worker.run, .{});
    defer b.cancel(io);
    a.await(io);
    b.await(io);

    try tw.end(.reset);
}
