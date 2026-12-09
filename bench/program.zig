//! Benchmarks of the whole `jig` program. Each one starts a core with
//! `jig serve --stdio` on the fake model, sends it requests on standard input
//! and waits for it to exit. The executable needs the `fake-model` build
//! option.
//!
//! Each run gets isolated home, state and runtime directories under `/tmp`, so
//! it reads no user configuration or session and stays within macOS's Unix
//! socket path limit.

const std = @import("std");

const session = @import("session.zig");
const session_dirs = @import("../src/session/dirs.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Maximum line length written by the core in a benchmark: one replayed message.
const line_max = 8 << 20;
/// Maximum number of lines `waitFor` reads before failing.
const wait_lines_max: u32 = 1_000_000;
/// How many times `measure` runs a program.
const sample_count = 5;

pub const Program = struct {
    name: []const u8,
    description: []const u8,
    /// Session size in megabytes for the core to resume. Zero starts a new session.
    session_mb: u32 = 0,
    /// Requests to send after `attach`, in order. `SESSION` stands for the
    /// session id. The runner waits for each step's `until` line.
    steps: []const Step = &.{},
};

pub const Step = struct {
    /// Request line to send before waiting, or empty to wait without sending.
    request: []const u8 = "",
    /// Prefix of the line to wait for.
    until: []const u8,
    /// Substring required in the matching `until` line. Without it, the run fails.
    expect: []const u8 = "",
};

pub const programs = [_]Program{
    .{
        .name = "core.start",
        .description = "Starts a core, attaches one UI and stops the core.",
    },
    .{
        .name = "core.turn",
        .description = "Starts a core, runs one turn and stops the core. " ++
            "The fake model replies at once, so the result is jig's own work.",
        .steps = &.{
            .{
                .request = "{\"id\":2,\"method\":\"subscribe\",\"params\":\"SESSION\"}",
                .until = "{\"id\":2,",
                .expect = "\"result\":",
            },
            .{
                .request = "{\"id\":3,\"method\":\"submit\",\"params\":{\"agent\":\"SESSION\",\"text\":\"ping\"}}",
                .until = "{\"id\":3,",
                .expect = "\"result\":",
            },
            .{
                .until = "{\"method\":\"run_end\"",
                .expect = "\"reason\":\"completed\"",
            },
        },
    },
    .{
        .name = "core.resume 40 MB",
        .description = "Starts a core on a 40 MB session, replays the session to one UI and stops the core. " ++
            "At exit, the core compresses the session file.",
        .session_mb = 40,
        .steps = &.{
            .{
                .request = "{\"id\":2,\"method\":\"subscribe\",\"params\":\"SESSION\"}",
                .until = "{\"id\":2,",
                .expect = "\"result\":",
            },
            .{
                .request = "{\"id\":3,\"method\":\"replay\",\"params\":{\"agent\":\"SESSION\"}}",
                .until = "{\"id\":3,",
                .expect = "\"result\":",
            },
        },
    },
};

pub const Result = struct {
    /// Wall time from process start to exit, minimum across runs.
    wall_ns: u64,
    /// User and system CPU time summed across threads, minimum across runs.
    /// Zero when the system does not report it.
    cpu_ns: u64,
    /// Peak resident memory, median across runs.
    rss: u64,
};

/// Runs `program` several times with the `jig` executable at `jig`.
pub fn measure(gpa: Allocator, io: Io, jig: []const u8, program: Program) !Result {
    var walls: [sample_count]u64 = undefined;
    var cpus: [sample_count]u64 = undefined;
    var rsses: [sample_count]u64 = undefined;
    for (&walls, &cpus, &rsses) |*wall, *cpu, *rss| {
        const run = try runOnce(gpa, io, &.{}, jig, program);
        wall.* = run.wall_ns;
        cpu.* = run.cpu_ns;
        rss.* = run.rss;
    }
    std.mem.sort(u64, &rsses, {}, std.sort.asc(u64));
    return .{
        .wall_ns = std.mem.min(u64, &walls),
        .cpu_ns = std.mem.min(u64, &cpus),
        .rss = rsses[sample_count / 2],
    };
}

const RunEnv = struct {
    tmp: Io.Dir,
    dir_name: []const u8,
    work: []const u8,
    argv: []const []const u8,
    env: std.process.Environ.Map,

    fn deinit(self: *RunEnv, io: Io) void {
        // ziglint-ignore: Z026
        self.tmp.deleteTree(io, self.dir_name) catch {};
        self.tmp.close(io);
        self.* = undefined;
    }
};

fn prepareRun(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    prefix: []const []const u8,
    jig: []const u8,
    program: Program,
) !RunEnv {
    var tmp = try Io.Dir.openDirAbsolute(io, "/tmp", .{});
    errdefer tmp.close(io);

    var rand: [8]u8 = undefined;
    io.random(&rand);
    const dir_name = try arena.print("jig-bench-{x}", .{rand});
    const work_rel = try Io.Dir.path.join(arena, &.{ dir_name, "work" });
    try tmp.createDirPath(io, work_rel);
    // ziglint-ignore: Z026
    errdefer tmp.deleteTree(io, dir_name) catch {};

    const root = try tmp.realPathFileAlloc(io, dir_name, arena);
    const work = try tmp.realPathFileAlloc(io, work_rel, arena);
    const state = try Io.Dir.path.join(arena, &.{ root, "state" });

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, prefix);
    try argv.appendSlice(arena, &.{
        try Io.Dir.cwd().realPathFileAlloc(io, jig, arena),
        "serve",
        "--stdio",
        "--model",
        "fake",
        "--no-init",
    });
    if (program.session_mb > 0) {
        var dir = try session_dirs.openDir(io, try Io.Dir.path.join(arena, &.{ state, "jig", "sessions" }), work);
        defer dir.close(io);
        try session.write(gpa, io, dir, @as(usize, program.session_mb) << 20);
        try argv.appendSlice(arena, &.{ "--session", session.id });
    }

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", root);
    try env.put("XDG_CONFIG_HOME", try Io.Dir.path.join(arena, &.{ root, "config" }));
    try env.put("XDG_STATE_HOME", state);
    try env.put("XDG_DATA_HOME", try Io.Dir.path.join(arena, &.{ root, "data" }));
    try env.put("XDG_CACHE_HOME", try Io.Dir.path.join(arena, &.{ root, "cache" }));
    try env.put("XDG_RUNTIME_DIR", root);
    try env.put("TMPDIR", root);
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");

    return .{
        .tmp = tmp,
        .dir_name = dir_name,
        .work = work,
        .argv = argv.items,
        .env = env,
    };
}

/// Runs `program` once with `prefix` before the `jig` command line, for
/// example a Valgrind command.
pub fn runOnce(gpa: Allocator, io: Io, prefix: []const []const u8, jig: []const u8, program: Program) !Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var prepared = try prepareRun(gpa, arena, io, prefix, jig, program);
    defer prepared.deinit(io);
    const read_buffer = try arena.alloc(u8, line_max);

    const start = Io.Clock.awake.now(io);
    var child = try std.process.spawn(io, .{
        .argv = prepared.argv,
        .cwd = .{ .path = prepared.work },
        .environ_map = &prepared.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
        .request_resource_usage_statistics = true,
    });
    errdefer child.kill(io);

    var reader = child.stdout.?.reader(io, read_buffer);
    var write_buffer: [1024]u8 = undefined;
    var writer = child.stdin.?.writer(io, &write_buffer);
    try exchange(arena, &reader.interface, &writer.interface, program.steps);

    const term = try child.wait(io);
    const wall_ns: u64 = @intCast(start.untilNow(io, .awake).nanoseconds);
    if (!term.success()) return error.ProgramFailed;
    return .{
        .wall_ns = wall_ns,
        .cpu_ns = cpuNs(child.resource_usage_statistics),
        .rss = child.resource_usage_statistics.getMaxRss() orelse 0,
    };
}

fn exchange(arena: Allocator, reader: *Io.Reader, writer: *Io.Writer, steps: []const Step) !void {
    try send(writer, "{\"id\":1,\"method\":\"attach\",\"params\":{\"version\":1,\"name\":\"bench\"}}");
    const attached = try waitFor(reader, "{\"id\":1,");
    const Attach = struct { result: struct { session: struct { id: []const u8 } } };
    const id = try arena.dupe(u8, (try std.json.parseFromSliceLeaky(Attach, arena, attached, .{
        .ignore_unknown_fields = true,
    })).result.session.id);

    for (steps) |step| {
        if (step.request.len > 0) {
            try send(writer, try std.mem.replaceOwned(u8, arena, step.request, "SESSION", id));
        }
        const line = try waitFor(reader, step.until);
        if (std.mem.find(u8, line, step.expect) == null) return error.UnexpectedLine;
    }
    try send(writer, "{\"id\":4,\"method\":\"stop\"}");
    while (true) {
        _ = reader.discardDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
    }
}

fn timevalNs(time: anytype) u64 {
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.usec)) * std.time.ns_per_us;
}

fn cpuNs(statistics: std.process.Child.ResourceUsageStatistics) u64 {
    const usage = statistics.rusage orelse return 0;
    return timevalNs(usage.utime) + timevalNs(usage.stime);
}

fn send(writer: *Io.Writer, line: []const u8) !void {
    try writer.writeAll(line);
    try writer.writeByte('\n');
    try writer.flush();
}

/// Returns the first line that starts with `prefix`.
fn waitFor(reader: *Io.Reader, prefix: []const u8) ![]const u8 {
    for (0..wait_lines_max) |_| {
        const line = try reader.takeDelimiterInclusive('\n');
        if (std.mem.startsWith(u8, line, prefix)) return line;
    }
    return error.TooManyLines;
}

/// Row name for the executable size.
pub const size_name = "jig.size";

/// Returns the size of the file at `path`, in bytes.
pub fn size(io: Io, path: []const u8) !u64 {
    return (try Io.Dir.cwd().statFile(io, path, .{})).size;
}

pub fn printHeader(writer: *Io.Writer) !void {
    try writer.print("\n{s:<32} {s:>13} {s:>13} {s:>12}\n", .{ "program", "wall ms", "cpu ms", "rss" });
}

pub fn printSize(writer: *Io.Writer, bytes: u64) !void {
    try writer.print("\n{s:<32} {d} bytes\n", .{ size_name, bytes });
}

pub fn printSizeJson(writer: *Io.Writer, bytes: u64) !void {
    try std.json.Stringify.value(.{ .name = size_name, .size = bytes }, .{}, writer);
    try writer.writeByte('\n');
}

pub fn printRow(writer: *Io.Writer, program: Program, result: Result) !void {
    try writer.print("\n{s}: {s}\n", .{ program.name, program.description });
    try writer.print("{s:<32} {d:>13.2} {d:>13.2} {d:>12}\n", .{
        program.name,
        @as(f64, @floatFromInt(result.wall_ns)) / std.time.ns_per_ms,
        @as(f64, @floatFromInt(result.cpu_ns)) / std.time.ns_per_ms,
        result.rss,
    });
}

pub fn printJson(writer: *Io.Writer, program: Program, result: Result) !void {
    try std.json.Stringify.value(.{
        .name = program.name,
        .description = program.description,
        .wall_ns = result.wall_ns,
        .cpu_ns = result.cpu_ns,
        .rss = result.rss,
    }, .{}, writer);
    try writer.writeByte('\n');
}

test "cpuNs sums user and system CPU time in nanoseconds" {
    const testing = std.testing;
    try testing.expectEqual(0, cpuNs(.{}));
    const Rusage = @typeInfo(@FieldType(std.process.Child.ResourceUsageStatistics, "rusage")).optional.child;
    var usage = std.mem.zeroes(Rusage);
    usage.utime.sec = 1;
    usage.utime.usec = 250_000;
    usage.stime.sec = 0;
    usage.stime.usec = 500_000;
    try testing.expectEqual(1_750_000_000, cpuNs(.{ .rusage = usage }));
}

test "exchange rejects an error response to submit instead of hanging" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const response =
        "{\"id\":1,\"result\":{\"session\":{\"id\":\"s1\"}}}\n" ++
        "{\"id\":2,\"result\":{}}\n" ++
        "{\"id\":3,\"error\":{\"code\":\"refused\",\"message\":\"no model\"}}\n";
    var reader: Io.Reader = .fixed(response);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    try testing.expectError(
        error.UnexpectedLine,
        exchange(arena_state.allocator(), &reader, &out.writer, programs[1].steps),
    );
}

test "exchange rejects an error response to subscribe" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const response =
        "{\"id\":1,\"result\":{\"session\":{\"id\":\"s1\"}}}\n" ++
        "{\"id\":2,\"error\":{\"code\":\"invalid\",\"message\":\"bad\"}}\n";
    var reader: Io.Reader = .fixed(response);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    try testing.expectError(
        error.UnexpectedLine,
        exchange(arena_state.allocator(), &reader, &out.writer, programs[2].steps),
    );
}
