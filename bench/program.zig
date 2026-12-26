//! Benchmarks of the whole `jig` program. Each one starts a core with
//! `jig serve --stdio` on the fake model, sends it requests on standard input
//! and waits for it to exit. The executable needs the `fake-model` build
//! option.
//!
//! Each run gets isolated home, state and runtime directories under `/tmp`, so
//! it reads no user configuration or session and stays within macOS's Unix
//! socket path limit.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const wire = @import("../src/protocol/wire.zig");
const session_dirs = @import("../src/session/dirs.zig");
const session = @import("session.zig");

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
    /// How many matching lines to wait for.
    count: u32 = 1,
    /// Substring required to match the line. Lines without it are skipped.
    with: []const u8 = "",
    /// Substring required in the matching `until` line. Without it, the run fails.
    expect: []const u8 = "",
};

/// Runs eight child agents that each stream 20000 deltas, while one client
/// subscribes with `params`.
fn streamSteps(comptime params: []const u8) []const Step {
    return &.{
        .{
            .request = "{\"id\":2,\"method\":\"subscribe\",\"params\":" ++ params ++ "}",
            .until = "{\"id\":2,",
            .expect = "\"result\":",
        },
        .{
            .request = "{\"id\":3,\"method\":\"prompt_send\"," ++
                "\"params\":{\"agent\":\"SESSION\",\"text\":\"agents 8 stream 20000\"}}",
            .until = "{\"id\":3,",
            .expect = "\"result\":",
        },
        .{
            .until = "{\"method\":\"job_ended\"",
            .count = 8,
            .expect = "\"completed\"",
        },
    };
}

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
                .request = "{\"id\":2,\"method\":\"subscribe\",\"params\":{\"agent\":\"SESSION\"}}",
                .until = "{\"id\":2,",
                .expect = "\"result\":",
            },
            .{
                .request = "{\"id\":3,\"method\":\"prompt_send\",\"params\":{\"agent\":\"SESSION\",\"text\":\"ping\"}}",
                .until = "{\"id\":3,",
                .expect = "\"result\":",
            },
            .{
                .until = "{\"method\":\"agent_updated\"",
                .with = "\"ended\":{",
                .expect = "\"reason\":\"completed\"",
            },
        },
    },
    .{
        .name = "core.agents",
        .description = "Starts a core and runs eight child agents that stream at once. " ++
            "One client gets only the end of each job.",
        .steps = streamSteps("{\"events\":[\"job_ended\"]}"),
    },
    .{
        .name = "core.agents all events",
        .description = "The same as core.agents, but the client gets every message of every agent.",
        .steps = streamSteps("{}"),
    },
    .{
        .name = "core.resume 40 MB",
        .description = "Starts a core on a 40 MB session, replays the session to one UI and stops the core. " ++
            "At exit, the core compresses the session file.",
        .session_mb = 40,
        .steps = &.{
            .{
                .request = "{\"id\":2,\"method\":\"subscribe\",\"params\":{\"agent\":\"SESSION\"}}",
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
        try session.write(gpa, io, dir, @as(usize, program.session_mb) << 20, .{});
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
    const attached = try waitFor(reader, "{\"id\":1,", "");
    const Attach = struct { result: struct { snapshot: struct { session: struct { id: []const u8 } } } };
    const id = try arena.dupe(u8, (try std.json.parseFromSliceLeaky(Attach, arena, attached, .{
        .ignore_unknown_fields = true,
    })).result.snapshot.session.id);

    for (steps) |step| {
        if (step.request.len > 0) {
            try send(writer, try std.mem.replaceOwned(u8, arena, step.request, "SESSION", id));
        }
        for (0..step.count) |_| {
            const line = try waitFor(reader, step.until, step.with);
            if (std.mem.find(u8, line, step.expect) == null) return error.UnexpectedLine;
        }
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

/// Returns the first line that starts with `prefix` and contains `part`.
fn waitFor(reader: *Io.Reader, prefix: []const u8, part: []const u8) ![]const u8 {
    for (0..wait_lines_max) |_| {
        const line = try reader.takeDelimiterInclusive('\n');
        if (std.mem.startsWith(u8, line, prefix) and std.mem.find(u8, line, part) != null) return line;
    }
    return error.TooManyLines;
}

/// Row name for the executable size.
pub const size_name = "jig.size";

pub const Size = struct {
    /// Executable file size in bytes.
    file: u64,
    /// Executable size without ELF `.debug` sections, in bytes. On macOS, debug
    /// info is stored in separate files, so this equals `file`.
    without_debug: u64,
};

const shstrtab_bytes_max = 16 << 20;

/// Returns the size of the executable at `path`.
pub fn size(gpa: Allocator, io: Io, path: []const u8) !Size {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const file_size = (try file.stat(io)).size;
    const debug_bytes = try debugBytesFile(gpa, io, file, file_size);
    const without_debug = std.math.sub(u64, file_size, debug_bytes) catch return error.InvalidElf;
    return .{ .file = file_size, .without_debug = without_debug };
}

/// Returns the total size in bytes of an ELF file's `.debug` sections, or zero
/// for another format.
fn debugBytesFile(gpa: Allocator, io: Io, file: Io.File, file_size: u64) !u64 {
    if (file_size < std.elf.MAGIC.len) return 0;
    var magic: [std.elf.MAGIC.len]u8 = undefined;
    if (try file.readPositionalAll(io, &magic, 0) != magic.len) return 0;
    if (!std.mem.eql(u8, &magic, std.elf.MAGIC)) return 0;

    var buf: [4096]u8 = undefined;
    var file_reader = file.reader(io, &buf);
    const header: std.elf.Header = try .read(&file_reader.interface);
    if (header.shnum == 0 or header.shstrndx == 0) return 0;
    if (header.shstrndx >= header.shnum) return error.InvalidElf;

    var strtab_iter = header.iterateSectionHeaders(&file_reader);
    strtab_iter.index = header.shstrndx;
    const shstr = (try strtab_iter.next()) orelse return error.InvalidElf;
    const strtab_end = std.math.add(u64, shstr.sh_offset, shstr.sh_size) catch return error.InvalidElf;
    if (strtab_end > file_size or shstr.sh_size > shstrtab_bytes_max) return error.InvalidElf;

    const names = try gpa.alloc(u8, @intCast(shstr.sh_size));
    defer gpa.free(names);
    if (try file.readPositionalAll(io, names, shstr.sh_offset) != names.len) return error.InvalidElf;

    var total: u64 = 0;
    var sections = header.iterateSectionHeaders(&file_reader);
    while (try sections.next()) |section| {
        if (section.sh_name >= names.len) return error.InvalidElf;
        if (section.sh_type == @backingInt(std.elf.SHT.NOBITS)) continue;
        const name = std.mem.sliceTo(names[section.sh_name..], 0);
        if (std.mem.startsWith(u8, name, ".debug")) {
            total = std.math.add(u64, total, section.sh_size) catch return error.InvalidElf;
        }
    }
    if (total > file_size) return error.InvalidElf;
    return total;
}

pub fn printHeader(writer: *Io.Writer) !void {
    try writer.print("\n{s:<32} {s:>13} {s:>13} {s:>12}\n", .{ "program", "wall ms", "cpu ms", "rss" });
}

pub fn printSize(writer: *Io.Writer, bytes: Size) !void {
    try writer.print("\n{s:<32} {d} bytes, {d} without debug info\n", .{
        size_name,
        bytes.file,
        bytes.without_debug,
    });
}

pub fn printSizeJson(writer: *Io.Writer, bytes: Size) !void {
    try std.json.Stringify.value(.{
        .name = size_name,
        .size = bytes.file,
        .size_without_debug = bytes.without_debug,
    }, .{}, writer);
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

fn writeTestElf(
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    shstrndx: u16,
    sections: []const std.elf.Elf64_Shdr,
    strtab: []const u8,
    pad_bytes: usize,
) !Io.File {
    const ehdr_size = @sizeOf(std.elf.Elf64_Ehdr);
    const shoff: u64 = ehdr_size + strtab.len + pad_bytes;
    var ehdr = std.mem.zeroes(std.elf.Elf64_Ehdr);
    @memcpy(ehdr.e_ident[0..4], std.elf.MAGIC);
    ehdr.e_ident[std.elf.EI_CLASS] = std.elf.ELFCLASS64;
    ehdr.e_ident[std.elf.EI_DATA] = std.elf.ELFDATA2LSB;
    ehdr.e_ident[std.elf.EI_VERSION] = 1;
    ehdr.e_type = .EXEC;
    ehdr.e_machine = .X86_64;
    ehdr.e_version = 1;
    ehdr.e_shoff = if (sections.len > 0) shoff else 0;
    ehdr.e_ehsize = ehdr_size;
    ehdr.e_shentsize = @sizeOf(std.elf.Elf64_Shdr);
    ehdr.e_shnum = @intCast(sections.len);
    ehdr.e_shstrndx = shstrndx;

    var file = try dir.createFile(io, name, .{ .read = true });
    errdefer file.close(io);
    var pos: u64 = 0;
    try file.writePositionalAll(io, std.mem.asBytes(&ehdr), pos);
    pos += ehdr_size;
    try file.writePositionalAll(io, strtab, pos);
    pos += strtab.len;
    if (pad_bytes > 0) {
        const zeros: [64]u8 = @splat(0);
        var rem = pad_bytes;
        while (rem > 0) {
            const n = @min(rem, zeros.len);
            try file.writePositionalAll(io, zeros[0..n], pos);
            pos += n;
            rem -= n;
        }
    }
    for (sections) |sh| {
        try file.writePositionalAll(io, std.mem.asBytes(&sh), pos);
        pos += @sizeOf(std.elf.Elf64_Shdr);
    }
    return file;
}

test "debugBytesFile sums non-NOBITS .debug sections and ignores non-ELF files" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const macho = try tmp.dir.createFile(testing.io, "macho", .{ .read = true });
    defer macho.close(testing.io);
    try macho.writePositionalAll(testing.io, "\xcf\xfa\xed\xfe\x00\x00\x00\x00", 0);
    try testing.expectEqual(0, try debugBytesFile(testing.allocator, testing.io, macho, 8));

    const strtab = "\x00.shstrtab\x00.text\x00.debug_info\x00.debug_bss\x00";
    const shstr_off = @sizeOf(std.elf.Elf64_Ehdr);
    const sections = [_]std.elf.Elf64_Shdr{
        std.mem.zeroes(std.elf.Elf64_Shdr),
        .{
            .sh_name = 1,
            .sh_type = @backingInt(std.elf.SHT.STRTAB),
            .sh_flags = 0,
            .sh_addr = 0,
            .sh_offset = shstr_off,
            .sh_size = strtab.len,
            .sh_link = 0,
            .sh_info = 0,
            .sh_addralign = 1,
            .sh_entsize = 0,
        },
        .{
            .sh_name = 11,
            .sh_type = @backingInt(std.elf.SHT.PROGBITS),
            .sh_flags = 0,
            .sh_addr = 0,
            .sh_offset = 0,
            .sh_size = 50,
            .sh_link = 0,
            .sh_info = 0,
            .sh_addralign = 1,
            .sh_entsize = 0,
        },
        .{
            .sh_name = 17,
            .sh_type = @backingInt(std.elf.SHT.PROGBITS),
            .sh_flags = 0,
            .sh_addr = 0,
            .sh_offset = 0,
            .sh_size = 120,
            .sh_link = 0,
            .sh_info = 0,
            .sh_addralign = 1,
            .sh_entsize = 0,
        },
        .{
            .sh_name = 29,
            .sh_type = @backingInt(std.elf.SHT.NOBITS),
            .sh_flags = 0,
            .sh_addr = 0,
            .sh_offset = 0,
            .sh_size = 400,
            .sh_link = 0,
            .sh_info = 0,
            .sh_addralign = 1,
            .sh_entsize = 0,
        },
    };
    const elf = try writeTestElf(testing.io, tmp.dir, "good.elf", 1, &sections, strtab, 128);
    defer elf.close(testing.io);
    const elf_size = (try elf.stat(testing.io)).size;
    try testing.expectEqual(120, try debugBytesFile(testing.allocator, testing.io, elf, elf_size));

    const stripped = try writeTestElf(testing.io, tmp.dir, "stripped.elf", 0, &sections, strtab, 0);
    defer stripped.close(testing.io);
    const stripped_size = (try stripped.stat(testing.io)).size;
    try testing.expectEqual(0, try debugBytesFile(testing.allocator, testing.io, stripped, stripped_size));

    const bad_shstrndx = try writeTestElf(testing.io, tmp.dir, "bad.elf", 9, &sections, strtab, 0);
    defer bad_shstrndx.close(testing.io);
    const bad_size = (try bad_shstrndx.stat(testing.io)).size;
    try testing.expectError(
        error.InvalidElf,
        debugBytesFile(testing.allocator, testing.io, bad_shstrndx, bad_size),
    );

    var oversized_sections = sections;
    oversized_sections[3].sh_size = 999_999;
    const oversized = try writeTestElf(testing.io, tmp.dir, "oversized.elf", 1, &oversized_sections, strtab, 0);
    defer oversized.close(testing.io);
    const oversized_size = (try oversized.stat(testing.io)).size;
    try testing.expectError(
        error.InvalidElf,
        debugBytesFile(testing.allocator, testing.io, oversized, oversized_size),
    );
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

test "exchange rejects an error response to prompt_send instead of hanging" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const response =
        "{\"id\":1,\"result\":{\"snapshot\":{\"session\":{\"id\":\"s1\"}}}}\n" ++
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

test "exchange waits for the agent_updated that ends the turn" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const response =
        "{\"id\":1,\"result\":{\"snapshot\":{\"session\":{\"id\":\"s1\"}}}}\n" ++
        "{\"id\":2,\"result\":{}}\n" ++
        "{\"id\":3,\"result\":{}}\n" ++
        "{\"method\":\"agent_updated\",\"params\":{\"id\":\"s1\",\"started_ms\":1}}\n" ++
        "{\"method\":\"agent_updated\",\"params\":{\"id\":\"s1\",\"ended\":{\"reason\":\"completed\",\"time\":2}}}\n";
    var reader: Io.Reader = .fixed(response);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    try exchange(arena_state.allocator(), &reader, &out.writer, programs[1].steps);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
    while (lines.next()) |line| {
        const req = try wire.readRequest(testing.allocator, line);
        req.deinit(testing.allocator);
    }
}

test "exchange rejects a failed ending agent_updated" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const response =
        "{\"id\":1,\"result\":{\"snapshot\":{\"session\":{\"id\":\"s1\"}}}}\n" ++
        "{\"id\":2,\"result\":{}}\n" ++
        "{\"id\":3,\"result\":{}}\n" ++
        "{\"method\":\"agent_updated\",\"params\":{\"id\":\"s1\",\"started_ms\":1}}\n" ++
        "{\"method\":\"agent_updated\",\"params\":{\"id\":\"s1\",\"ended\":{\"reason\":\"failed\",\"time\":2}}}\n";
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
        "{\"id\":1,\"result\":{\"snapshot\":{\"session\":{\"id\":\"s1\"}}}}\n" ++
        "{\"id\":2,\"error\":{\"code\":\"invalid\",\"message\":\"bad\"}}\n";
    var reader: Io.Reader = .fixed(response);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    try testing.expectError(
        error.UnexpectedLine,
        exchange(arena_state.allocator(), &reader, &out.writer, programs[2].steps),
    );
}

test "all benchmark program steps parse as valid protocol requests" {
    const testing = std.testing;
    for (programs) |prog| {
        for (prog.steps) |step| {
            if (step.request.len == 0) continue;
            const req = try wire.readRequest(testing.allocator, step.request);
            req.deinit(testing.allocator);
        }
    }
}
