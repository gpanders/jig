//! Test runner supporting optional process-level sharding via `JIG_TEST_SHARD=<i>/<n>`, test times and a time budget.

const std = @import("std");
const fuzz_abi = std.Build.abi.fuzz;
const assert = std.debug.assert;
const panic = std.debug.panic;
const Io = std.Io;
const testing = std.testing;
const builtin = @import("builtin");

const timing = @import("test_timing.zig");

/// The allocator for `std.debug`'s unwinder: one that frees.
///
/// Workaround for a Zig bug. The default is an arena that keeps the
/// unwinder's memory for every stack trace that `std.testing.allocator`
/// records, so a long run grows without bound.
pub const debug = struct {
    pub fn getDebugInfoAllocator() std.mem.Allocator {
        return std.heap.smp_allocator;
    }
};

pub const std_options: std.Options = .{
    .logFn = log,
};

/// Backs `std.testing.allocator`: the page allocator without `remap`.
/// ThreadSanitizer does not intercept `mremap`, so it would report a race
/// between two threads that used the same addresses before and after a move.
/// A block that grows is allocated again and the old pages are unmapped.
const test_backing: std.mem.Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = std.heap.PageAllocator.vtable.alloc,
        .resize = std.heap.PageAllocator.vtable.resize,
        .remap = std.mem.Allocator.noRemap,
        .free = std.heap.PageAllocator.vtable.free,
    },
};

/// Frames of the stack trace that `std.testing.allocator` records for each
/// allocation. A ThreadSanitizer build records none, which halves its run
/// time. A plain test run shows where a leaked allocation was made.
const stack_trace_frames: usize = if (builtin.sanitize_thread)
    0
else
    (std.heap.SafeAllocator.Options{}).stack_trace_frames;

/// The `Io` for stack traces. Its futex waits block cancellation.
///
/// Workaround for a Zig bug on macOS. `std.debug.SelfInfo.MachO.findModule`
/// locks its mutex with a cancelable lock.
/// `std.debug.captureCurrentStackTrace` does not block cancellation.
/// `std.testing.allocator` captures a stack trace for each allocation. If a
/// canceling task waits on that mutex, the wait consumes the cancellation.
/// The task then cannot be canceled, and the test deadlocks.
pub const std_options_debug_io: Io = .{
    .userdata = Io.Threaded.global_single_threaded,
    .vtable = &debug_io_vtable,
};

const debug_io_vtable: Io.VTable = blk: {
    var v = Io.Threaded.global_single_threaded.io().vtable.*;
    v.futexWait = debugFutexWait;
    break :blk v;
};

fn debugFutexWait(
    userdata: ?*anyopaque,
    ptr: *const u32,
    expected: u32,
    timeout: Io.Timeout,
) Io.Cancelable!void {
    const prev = runner_threaded_io.swapCancelProtection(.blocked);
    defer _ = runner_threaded_io.swapCancelProtection(prev);
    return runner_threaded_io.vtable.futexWait(userdata, ptr, expected, timeout);
}

const Shard = struct {
    index: usize = 0,
    count: usize = 1,

    fn fromEnviron(environ: std.process.Environ) Shard {
        const raw = environ.getPosix("JIG_TEST_SHARD") orelse return .{};
        const slash = std.mem.findScalar(u8, raw, '/') orelse return .{};
        const idx = std.fmt.parseUnsigned(usize, raw[0..slash], 10) catch return .{};
        const count = std.fmt.parseUnsigned(usize, raw[slash + 1 ..], 10) catch return .{};
        if (count == 0 or idx >= count) panic("invalid JIG_TEST_SHARD: {s}", .{raw});
        return .{ .index = idx, .count = count };
    }

    fn len(self: Shard, total: usize) usize {
        if (self.index >= total) return 0;
        return (total - self.index + self.count - 1) / self.count;
    }

    fn realIndex(self: Shard, local: usize) usize {
        return local * self.count + self.index;
    }
};

var log_err_count: usize = 0;
var fba: std.heap.FixedBufferAllocator = .init(&fba_buffer);
var fba_buffer: [8192]u8 = undefined;
var stdin_buffer: [4096]u8 = undefined;
var stdout_buffer: [4096]u8 = undefined;
var stdin_reader: Io.File.Reader = undefined;
var stdout_writer: Io.File.Writer = undefined;
const runner_threaded_io: Io = Io.Threaded.global_single_threaded.io();

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();

    const args = init.args.toSlice(fba.allocator()) catch |err|
        panic("unable to parse command line args: {t}", .{err});

    var listen = false;
    var cache_dir: ?[]const u8 = null;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--listen=-")) {
            listen = true;
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            testing.random_seed = std.fmt.parseUnsigned(u32, arg["--seed=".len..], 0) catch
                @panic("unable to parse --seed command line argument");
        } else if (std.mem.startsWith(u8, arg, "--cache-dir=")) {
            cache_dir = arg["--cache-dir=".len..];
        } else {
            panic("unrecognized command line argument: {s}", .{arg});
        }
    }

    if (builtin.fuzz) {
        fuzz_abi.fuzzer_init(.fromSlice(cache_dir orelse @panic("missing --cache-dir=[path] argument")));
    }

    const shard: Shard = .fromEnviron(init.environ);
    if (listen) {
        return mainServer(init, shard) catch |err| panic("internal test runner failure: {t}", .{err});
    }
    return mainTerminal(init, shard);
}

fn mainServer(init: std.process.Init.Minimal, shard: Shard) !void {
    @disableInstrumentation();
    stdin_reader = .initStreaming(.stdin(), runner_threaded_io, &stdin_buffer);
    stdout_writer = .initStreaming(.stdout(), runner_threaded_io, &stdout_buffer);
    var server: std.zig.Server = .{
        .in = &stdin_reader.interface,
        .out = &stdout_writer.interface,
    };
    try server.serveStringMessage(.zig_version, builtin.zig_version_string);

    const test_fns = builtin.test_functions;
    const count = shard.len(test_fns.len);

    while (true) {
        const hdr = try server.receiveMessage();
        switch (hdr.tag) {
            .exit => return std.process.exit(0),
            .query_test_metadata => {
                var sa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
                defer if (sa.deinit() != 0) @panic("internal test runner memory leak");
                const gpa = sa.allocator();

                var string_bytes: std.ArrayList(u8) = .empty;
                defer string_bytes.deinit(gpa);
                try string_bytes.append(gpa, 0);

                const names = try gpa.alloc(u32, count);
                defer gpa.free(names);
                const expected_panic_msgs = try gpa.alloc(u32, count);
                defer gpa.free(expected_panic_msgs);

                for (0..count) |local| {
                    const test_fn = test_fns[shard.realIndex(local)];
                    names[local] = @intCast(string_bytes.items.len);
                    try string_bytes.ensureUnusedCapacity(gpa, test_fn.name.len + 1);
                    string_bytes.appendSliceAssumeCapacity(test_fn.name);
                    string_bytes.appendAssumeCapacity(0);
                    expected_panic_msgs[local] = 0;
                }

                try server.serveTestMetadata(.{
                    .names = names,
                    .expected_panic_msgs = expected_panic_msgs,
                    .string_bytes = string_bytes.items,
                });
            },
            .run_test => {
                testing.environ = init.environ;
                testing.allocator_instance = .init(test_backing, .{
                    .canary = 0xc3a701ba,
                    .check_write_after_free = true,
                    .stack_trace_frames = stack_trace_frames,
                });
                testing.io_instance = .init(testing.allocator, .{
                    .argv0 = .init(init.args),
                    .environ = init.environ,
                });
                log_err_count = 0;
                const local = try server.receiveBody_u32();
                const test_fn = test_fns[shard.realIndex(local)];
                is_fuzz_test = false;

                try server.serveStringMessage(.test_started, &.{});

                const TestResults = std.zig.Server.Message.TestResults;
                const status: TestResults.Status = if (test_fn.func()) |v| s: {
                    v;
                    break :s .pass;
                } else |err| switch (err) {
                    error.SkipZigTest => .skip,
                    else => s: {
                        if (@errorReturnTrace()) |trace| {
                            std.debug.dumpErrorReturnTrace(trace);
                        }
                        break :s .fail;
                    },
                };
                testing.io_instance.deinit();
                const leak_count = testing.allocator_instance.deinit();
                try server.serveTestResults(.{
                    .index = local,
                    .flags = .{
                        .status = status,
                        .fuzz = is_fuzz_test,
                        .log_err_count = std.math.lossyCast(
                            @FieldType(TestResults.Flags, "log_err_count"),
                            log_err_count,
                        ),
                        .leak_count = std.math.lossyCast(
                            @FieldType(TestResults.Flags, "leak_count"),
                            leak_count,
                        ),
                    },
                });
            },
            .start_fuzzing => {
                if (!builtin.fuzz) unreachable;
                try startFuzzing(init, &server);
            },
            else => {
                std.debug.print("unsupported message: {x}\n", .{@backingInt(hdr.tag)});
                std.process.exit(1);
            },
        }
    }
}

fn startFuzzing(init: std.process.Init.Minimal, server: *std.zig.Server) !void {
    var gpa_instance: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer if (gpa_instance.deinit() != 0) @panic("internal test runner memory leak");
    const gpa = gpa_instance.allocator();
    var io_instance: Io.Threaded = .init(gpa, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    defer io_instance.deinit();

    const mode: fuzz_abi.LimitKind = @fromBackingInt(@intCast(try server.receiveBody_u8()));
    const amount_or_instance = try server.receiveBody_u64();
    const main_instance = mode == .iterations or amount_or_instance == 0;
    if (main_instance) {
        const coverage = fuzz_abi.fuzzer_coverage();
        try server.serveCoverageIdMessage(coverage.id, coverage.runs, coverage.unique, coverage.seen);
    }

    const n_tests: u32 = try server.receiveBody_u32();
    const test_indexes = try gpa.alloc(u32, n_tests);
    defer gpa.free(test_indexes);
    fuzz_runner = .{
        .indexes = test_indexes,
        .server = server,
        .gpa = gpa,
        .threaded_io = &io_instance,
        .input_poller = undefined,
    };

    var large_name: std.ArrayList(u8) = .empty;
    defer large_name.deinit(gpa);
    for (test_indexes) |*index| {
        const name_len = try server.receiveBody_u32();
        const name = if (name_len <= server.in.buffer.len) try server.in.take(name_len) else name: {
            try large_name.resize(gpa, name_len);
            try server.in.readSliceAll(large_name.items);
            break :name large_name.items;
        };
        index.* = for (builtin.test_functions, 0..) |test_fn, test_index| {
            if (std.mem.eql(u8, name, test_fn.name)) break @intCast(test_index);
        } else panic("fuzz test {s} no longer exists", .{name});
        if (main_instance) {
            const entry = @intFromPtr(builtin.test_functions[index.*].func);
            try server.serveU64Message(.fuzz_start_addr, fuzz_abi.fuzzer_unslide_address(entry));
        }
    }

    fuzzing = true;
    fuzz_abi.fuzzer_main(n_tests, testing.random_seed, mode, amount_or_instance);
    assert(mode != .forever);
    std.process.exit(0);
}

fn mainTerminal(init: std.process.Init.Minimal, shard: Shard) void {
    @disableInstrumentation();
    if (builtin.fuzz) @panic("fuzz test requires server");
    const test_fns = builtin.test_functions;
    const count = shard.len(test_fns.len);
    var ok_count: usize = 0;
    var skip_count: usize = 0;
    var fail_count: usize = 0;
    const root_node = std.Progress.start(runner_threaded_io, .{
        .root_name = "Test",
        .estimated_total_items = count,
    });
    const have_tty = Io.File.stderr().isTty(runner_threaded_io) catch unreachable;

    var leaks: usize = 0;
    var report: timing.Report = .{};
    const slow = timing.seconds(init.environ.getPosix("JIG_TEST_SLOW_S"));
    const budget = timing.seconds(init.environ.getPosix("JIG_TEST_BUDGET_S"));
    for (0..count) |local| {
        const test_fn = test_fns[shard.realIndex(local)];
        testing.allocator_instance = .init(test_backing, .{
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
            .stack_trace_frames = stack_trace_frames,
        });
        testing.io_instance = .init(testing.allocator, .{
            .argv0 = .init(init.args),
            .environ = init.environ,
        });
        defer {
            testing.io_instance.deinit();
            if (testing.allocator_instance.deinit() != 0) leaks += 1;
        }
        testing.log_level = .warn;
        testing.environ = init.environ;

        const test_node = root_node.start(test_fn.name, 0);
        if (!have_tty) {
            std.debug.print("{d}/{d} {s}...", .{ local + 1, count, test_fn.name });
        }
        const started: Io.Timestamp = .now(runner_threaded_io, .awake);
        const result = test_fn.func();
        const duration = started.untilNow(runner_threaded_io, .awake);
        report.add(test_fn.name, duration);
        defer if (slow) |limit| if (duration.nanoseconds > limit.nanoseconds) {
            std.debug.print("{d}/{d} {s} took {f}\n", .{ local + 1, count, test_fn.name, duration });
        };

        if (result) |_| {
            ok_count += 1;
            test_node.end();
            if (!have_tty) std.debug.print("OK\n", .{});
        } else |err| switch (err) {
            error.SkipZigTest => {
                skip_count += 1;
                if (have_tty) {
                    std.debug.print("{d}/{d} {s}...SKIP\n", .{ local + 1, count, test_fn.name });
                } else {
                    std.debug.print("SKIP\n", .{});
                }
                test_node.end();
            },
            else => {
                fail_count += 1;
                if (have_tty) {
                    std.debug.print("{d}/{d} {s}...FAIL ({t})\n", .{ local + 1, count, test_fn.name, err });
                } else {
                    std.debug.print("FAIL ({t})\n", .{err});
                }
                if (@errorReturnTrace()) |trace| {
                    std.debug.dumpErrorReturnTrace(trace);
                }
                test_node.end();
            },
        }
    }
    root_node.end();
    var buffer: [4096]u8 = undefined;
    const write_result: Io.Writer.Error!bool = blk: {
        const stderr = std.debug.lockStderr(&buffer);
        defer std.debug.unlockStderr();
        const writer = &stderr.file_writer.interface;
        const result = report.write(writer, budget) catch |err| break :blk err;
        writer.flush() catch |err| break :blk err;
        break :blk result;
    };
    const over_budget = write_result catch |err| panic("unable to write the test times: {t}", .{err});
    if (ok_count == count) {
        std.debug.print("All {d} tests passed.\n", .{ok_count});
    } else {
        std.debug.print("{d} passed; {d} skipped; {d} failed.\n", .{ ok_count, skip_count, fail_count });
    }
    if (log_err_count != 0) {
        std.debug.print("{d} errors were logged.\n", .{log_err_count});
    }
    if (leaks != 0) {
        std.debug.print("{d} tests leaked memory.\n", .{leaks});
    }
    if (leaks != 0 or log_err_count != 0 or fail_count != 0 or over_budget) {
        std.process.exit(1);
    }
}

pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    @disableInstrumentation();
    if (@backingInt(message_level) <= @backingInt(std.log.Level.err)) {
        log_err_count +|= 1;
    }
    if (@backingInt(message_level) <= @backingInt(testing.log_level)) {
        std.debug.print(
            "[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n",
            args,
        );
    }
}

var is_fuzz_test: bool = undefined;
var fuzzing = false;
var fuzz_runner: if (builtin.fuzz) struct {
    indexes: []u32,
    server: *std.zig.Server,
    gpa: std.mem.Allocator,
    threaded_io: *Io.Threaded,
    input_poller: Io.Future(Io.Cancelable!void),

    comptime {
        @export(&runTest, .{ .name = "runner_test_run" });
        @export(&testName, .{ .name = "runner_test_name" });
        @export(&broadcastInput, .{ .name = "runner_broadcast_input" });
        @export(&startInputPoller, .{ .name = "runner_start_input_poller" });
        @export(&stopInputPoller, .{ .name = "runner_stop_input_poller" });
        @export(&futexWait, .{ .name = "runner_futex_wait" });
        @export(&futexWake, .{ .name = "runner_futex_wake" });
    }

    fn runTest(i: u32) callconv(.c) void {
        @disableInstrumentation();
        fuzz_runner.server.serveU32Message(.fuzz_test_change, i) catch |err| switch (err) {
            error.WriteFailed => panic("failed to write to stdout: {t}", .{stdout_writer.err.?}),
        };
        testing.allocator_instance = .init(test_backing, .{
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
            .stack_trace_frames = stack_trace_frames,
        });
        defer if (testing.allocator_instance.deinit() != 0) std.process.exit(1);
        is_fuzz_test = false;
        testing.io_instance = .init(testing.allocator, .{
            .argv0 = fuzz_runner.threaded_io.argv0,
            .environ = fuzz_runner.threaded_io.environ.process_environ,
        });
        defer testing.io_instance.deinit();
        builtin.test_functions[fuzz_runner.indexes[i]].func() catch |err| switch (err) {
            error.SkipZigTest => return,
            else => {
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
                std.debug.print("failed with error.{t}\n", .{err});
                std.process.exit(1);
            },
        };
        if (!is_fuzz_test) @panic("missed call to std.testing.fuzz");
        if (log_err_count != 0) @panic("error logs detected");
    }

    fn testName(i: u32) callconv(.c) fuzz_abi.Slice {
        @disableInstrumentation();
        return .fromSlice(builtin.test_functions[fuzz_runner.indexes[i]].name);
    }

    fn broadcastInput(test_i: u32, bytes: fuzz_abi.Slice) callconv(.c) void {
        @disableInstrumentation();
        fuzz_runner.server.serveBroadcastFuzzInputMessage(test_i, bytes.toSlice()) catch |err| switch (err) {
            error.WriteFailed => panic("failed to write to stdout: {t}", .{stdout_writer.err.?}),
        };
    }

    fn startInputPoller() callconv(.c) void {
        @disableInstrumentation();
        const io = fuzz_runner.threaded_io.io();
        fuzz_runner.input_poller = io.concurrent(inputPoller, .{}) catch |err| switch (err) {
            error.ConcurrencyUnavailable => @panic("failed to spawn concurrent fuzz input poller"),
        };
    }

    fn stopInputPoller() callconv(.c) void {
        @disableInstrumentation();
        assert(fuzz_runner.input_poller.cancel(fuzz_runner.threaded_io.io()) == error.Canceled);
    }

    fn futexWait(ptr: *const u32, expected: u32) callconv(.c) bool {
        @disableInstrumentation();
        return fuzz_runner.threaded_io.io().futexWait(u32, ptr, expected) == error.Canceled;
    }

    fn futexWake(ptr: *const u32, waiters: u32) callconv(.c) void {
        @disableInstrumentation();
        fuzz_runner.threaded_io.io().futexWake(u32, ptr, waiters);
    }

    fn inputPoller() Io.Cancelable!void {
        @disableInstrumentation();
        switch (readInputs()) {
            error.Canceled => |err| return err,
            error.ReadFailed => {
                if (stdin_reader.err.? == error.Canceled) return error.Canceled;
                panic("failed to read from stdin: {t}", .{stdin_reader.err.?});
            },
            error.EndOfStream => @panic("unexpected end of stdin"),
        }
    }

    fn readInputs() (Io.Cancelable || Io.Reader.Error) {
        @disableInstrumentation();
        const server = fuzz_runner.server;
        var large_bytes: std.ArrayList(u8) = .empty;
        defer large_bytes.deinit(fuzz_runner.gpa);
        while (true) {
            const hdr = try server.receiveMessage();
            if (hdr.tag != .new_fuzz_input) panic("unexpected message: {x}\n", .{@backingInt(hdr.tag)});
            const test_i = try server.receiveBody_u32();
            const input_len = hdr.bytes_len - 4;
            const bytes = if (input_len <= server.in.buffer.len) try server.in.take(input_len) else bytes: {
                large_bytes.resize(fuzz_runner.gpa, @intCast(input_len)) catch @panic("OOM");
                try server.in.readSliceAll(large_bytes.items);
                break :bytes large_bytes.items;
            };
            if (fuzz_abi.fuzzer_receive_input(test_i, .fromSlice(bytes))) return error.Canceled;
        }
    }
} else void = undefined;

pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    @disableInstrumentation();
    is_fuzz_test = true;
    if (log_err_count != 0) @panic("error logs detected");

    const global = struct {
        var ctx: @TypeOf(context) = undefined;

        fn testOneInput() callconv(.c) bool {
            @disableInstrumentation();
            testing.allocator_instance = .init(test_backing, .{
                .canary = 0xcacce5e0,
                .check_write_after_free = true,
                .stack_trace_frames = stack_trace_frames,
            });
            defer if (testing.allocator_instance.deinit() != 0) std.process.exit(1);
            log_err_count = 0;
            testOne(ctx, @constCast(&testing.Smith{ .in = null })) catch |err| switch (err) {
                error.SkipZigTest => return true,
                else => {
                    if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
                    std.debug.print("failed with error.{t}\n", .{err});
                    std.process.exit(1);
                },
            };
            if (log_err_count != 0) {
                std.debug.print("error logs detected\n", .{});
                std.process.exit(1);
            }

            return false;
        }
    };

    if (builtin.fuzz and fuzzing) {
        const allocator_state = testing.allocator_instance;
        defer testing.allocator_instance = allocator_state;
        global.ctx = context;
        fuzz_abi.fuzzer_set_test(&global.testOneInput);
        for (options.corpus) |input| fuzz_abi.fuzzer_new_input(.fromSlice(input));
        fuzz_abi.fuzzer_start_test();
        return;
    }

    for (options.corpus) |input| {
        var smith: testing.Smith = .{ .in = input };
        try testOne(context, &smith);
    }

    var smith: testing.Smith = .{ .in = "" };
    try testOne(context, &smith);
}
