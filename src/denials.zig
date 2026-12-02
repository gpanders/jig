//! Tracks kernel sandbox denials per tool call. Each call's profile carries a
//! tag (see `sandbox.tagged`) that `Watch` parses from kernel denial logs.

const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Denial = struct {
    /// The name of the process that was denied.
    process: []const u8,
    /// The Seatbelt operation, such as `file-write-create`.
    operation: []const u8,
    /// Denied target (such as a file path). May be empty.
    target: []const u8,
};

pub const Tagged = struct { call: u64, denial: Denial };

/// The denial in a kernel log message of the sandbox, when the message has
/// the tag of a call of the core `pid`. The result points into `message`.
pub fn parse(message: []const u8, pid: std.posix.pid_t) ?Tagged {
    const start = std.mem.find(u8, message, "Sandbox: ") orelse return null;
    const newline = std.mem.findScalarPos(u8, message, start, '\n') orelse return null;
    const call = callOf(std.mem.trim(u8, message[newline + 1 ..], " \n"), pid) orelse return null;
    const line = message[start + "Sandbox: ".len .. newline];
    const open = std.mem.findScalar(u8, line, '(') orelse return null;
    const deny = std.mem.find(u8, line, ") deny(") orelse return null;
    const after = std.mem.findScalarPos(u8, line, deny + ") deny(".len, ')') orelse return null;
    const rest = std.mem.trimStart(u8, line[after + 1 ..], " ");
    const space = std.mem.findScalar(u8, rest, ' ') orelse rest.len;
    if (space == 0) return null;
    return .{ .call = call, .denial = .{
        .process = line[0..open],
        .operation = rest[0..space],
        .target = std.mem.trimStart(u8, rest[space..], " "),
    } };
}

/// The tag of `call` of the core `pid`, in `buffer`.
pub fn tag(buffer: []u8, pid: std.posix.pid_t, call: u64) []const u8 {
    return std.mem.print(buffer, "jig-{d}-{d}", .{ pid, call }) catch unreachable;
}

pub const max_tag = "jig--".len + 20 + 20;

fn callOf(text: []const u8, pid: std.posix.pid_t) ?u64 {
    var buffer: [max_tag]u8 = undefined;
    const prefix = std.mem.print(&buffer, "jig-{d}-", .{pid}) catch return null;
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    return std.fmt.parseInt(u64, text[prefix.len..], 10) catch null;
}

/// The denials of each call, until the call takes them. Safe from any task.
pub const Record = struct {
    gpa: Allocator,
    io: Io,
    lock: Io.Mutex = .init,
    changed: Io.Condition = .init,
    closed: bool = false,
    calls: std.ArrayList(Call) = .empty,

    /// A call that is never taken, such as one that was interrupted, makes
    /// room for newer ones.
    const max_calls = 64;
    const max_denials = 32;

    const Call = struct {
        id: u64,
        arena: std.heap.ArenaAllocator,
        denials: std.ArrayList(Denial) = .empty,
    };

    pub fn init(gpa: Allocator, io: Io) Record {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Record) void {
        for (self.calls.items) |*call| call.arena.deinit();
        self.calls.deinit(self.gpa);
        self.* = undefined;
    }

    /// Keeps `denial` for `call`, once.
    pub fn add(self: *Record, call: u64, denial: Denial) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const found = for (self.calls.items) |*item| {
            if (item.id == call) break item;
        } else found: {
            if (self.calls.items.len == max_calls) {
                var oldest = self.calls.orderedRemove(0);
                oldest.arena.deinit();
            }
            self.calls.append(self.gpa, .{ .id = call, .arena = .init(self.gpa) }) catch return;
            break :found &self.calls.items[self.calls.items.len - 1];
        };
        if (found.denials.items.len == max_denials) return;
        for (found.denials.items) |known| {
            if (std.mem.eql(
                u8,
                known.operation,
                denial.operation,
            ) and std.mem.eql(
                u8,
                known.target,
                denial.target,
            ) and std.mem.eql(u8, known.process, denial.process)) return;
        }
        const arena = found.arena.allocator();
        const copy: Denial = .{
            .process = arena.dupe(u8, denial.process) catch return,
            .operation = arena.dupe(u8, denial.operation) catch return,
            .target = arena.dupe(u8, denial.target) catch return,
        };
        found.denials.append(arena, copy) catch return;
        self.changed.broadcast(self.io);
    }

    pub fn close(self: *Record) void {
        self.lock.lockUncancelable(self.io);
        self.closed = true;
        self.changed.broadcast(self.io);
        self.lock.unlock(self.io);
    }

    fn hasLocked(self: *const Record, call: u64) bool {
        for (self.calls.items) |item| {
            if (item.id == call) return item.denials.items.len > 0;
        }
        return false;
    }

    /// Whether a denial of `call` came.
    pub fn has(self: *Record, call: u64) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.hasLocked(call);
    }

    /// Waits until a denial arrives for `call`, the record closes, or `timeout` elapses.
    pub fn waitFor(self: *Record, call: u64, timeout: Io.Duration) void {
        const deadline = Io.Clock.awake.now(self.io).addDuration(timeout);
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        while (!self.closed and !self.hasLocked(call)) {
            const now = Io.Clock.awake.now(self.io);
            const remaining = now.durationTo(deadline);
            if (remaining.nanoseconds <= 0) break;
            self.changed.waitTimeout(self.io, &self.lock, .{
                .duration = .{ .raw = remaining, .clock = .awake },
            }) catch break;
        }
    }

    /// Removes the denials of `call` and returns them in `arena`.
    pub fn take(self: *Record, arena: Allocator, call: u64) Allocator.Error![]const Denial {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const index = for (self.calls.items, 0..) |item, index| {
            if (item.id == call) break index;
        } else return &.{};
        var found = self.calls.orderedRemove(index);
        defer found.arena.deinit();
        const denials = try arena.alloc(Denial, found.denials.items.len);
        for (found.denials.items, denials) |denial, *copy| copy.* = .{
            .process = try arena.dupe(u8, denial.process),
            .operation = try arena.dupe(u8, denial.operation),
            .target = try arena.dupe(u8, denial.target),
        };
        return denials;
    }
};

/// Reads the sandbox's denials from the kernel log, with `log stream`, into
/// a `Record`. Only on macOS.
pub const Watch = struct {
    gpa: Allocator,
    io: Io,
    pid: std.posix.pid_t,
    record: Record,
    process: std.process.Child,
    stdout: Io.File,
    reading: ?Io.Future(void) = null,
    /// Set after the first line from `log stream`, or when the stream ends.
    ready: Io.Event = .unset,
    /// Set once the reader stops.
    done: std.atomic.Value(bool) = .init(false),

    /// How long a call waits after its command ended for denials that are
    /// still on their way.
    pub const settle: Io.Duration = .fromMilliseconds(25);

    pub fn start(gpa: Allocator, io: Io) !*Watch {
        if (!builtin.os.tag.isDarwin()) return error.Unsupported;
        const pid = std.c.getpid();
        var buffer: [128]u8 = undefined;
        const predicate = try std.mem.print(
            &buffer,
            "sender == \"Sandbox\" AND eventMessage CONTAINS \"jig-{d}-\"",
            .{pid},
        );
        var process = try spawnLog(io, predicate);
        errdefer {
            process.stdin.?.close(io);
            process.stdin = null;
            // ziglint-ignore: Z026
            _ = process.wait(io) catch {};
        }
        const stdout = process.stdout.?;
        process.stdout = null;
        errdefer stdout.close(io);
        const self = try gpa.create(Watch);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .pid = pid, .record = .init(gpa, io), .process = process, .stdout = stdout };
        self.reading = try io.concurrent(read, .{self});
        // ziglint-ignore: Z026
        self.ready.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }) catch {};
        return self;
    }

    pub fn stop(self: *Watch) void {
        if (self.process.stdin) |stdin| stdin.close(self.io);
        self.process.stdin = null;
        // ziglint-ignore: Z026
        _ = self.process.wait(self.io) catch {};
        if (self.reading) |*task| task.cancel(self.io);
        self.stdout.close(self.io);
        self.record.deinit();
        self.gpa.destroy(self);
    }

    /// The log is sometimes late by half a second, so a call that received a
    /// denial error waits this long for its first denial record.
    pub const expect_limit_ms = 1000;

    /// Waits for denials on their way, then removes the denials of `call`
    /// and returns them in `arena`. With `expected`, the command said that
    /// it was denied, so the wait lasts until a denial came, up to
    /// `expect_limit_ms`.
    pub fn take(
        self: *Watch,
        arena: Allocator,
        call: u64,
        expected: bool,
    ) Allocator.Error![]const Denial {
        if (expected) {
            self.record.waitFor(call, .fromMilliseconds(expect_limit_ms));
        }
        if (!self.done.load(.acquire)) {
            // ziglint-ignore: Z026
            Io.sleep(self.io, settle, .awake) catch {};
        }
        return self.record.take(arena, call);
    }

    fn read(self: *Watch) void {
        var buffer: [16 * 1024]u8 = undefined;
        var reader = self.stdout.readerStreaming(self.io, &buffer);
        self.readLog(&reader.interface);
    }

    fn readLog(self: *Watch, reader: *Io.Reader) void {
        defer {
            self.done.store(true, .release);
            self.record.close();
            self.ready.set(self.io);
        }
        while (true) {
            const line = (reader.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    _ = reader.discardDelimiterInclusive('\n') catch return;
                    continue;
                },
                else => return,
            }) orelse return;
            self.ready.set(self.io);
            self.recordLine(line);
        }
    }

    fn recordLine(self: *Watch, line: []const u8) void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const Entry = struct { eventMessage: []const u8 = "" };
        const entry = std.json.parseFromSliceLeaky(
            Entry,
            arena_state.allocator(),
            line,
            .{ .ignore_unknown_fields = true },
        ) catch return;
        const found = parse(entry.eventMessage, self.pid) orelse return;
        self.record.add(found.call, found.denial);
    }
};

/// Starts `log stream` with `predicate`, its lines on the stdout of the child.
/// Closing the stdin of the child ends it.
fn spawnLog(io: Io, predicate: []const u8) !std.process.Child {
    // The shell closes stdout so an early exit of `log stream` hits EOF,
    // and ends `log stream` once its input closes.
    const script = "/usr/bin/log stream --style ndjson --predicate \"$1\" & exec >&-; read -r line; kill $!";
    return std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", script, "sh", predicate },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
}

const testing = std.testing;

test "log stream ends on EOF when parent writer closes" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const io = testing.io;
    var process = try spawnLog(io, "eventMessage CONTAINS \"jig-test-input-closed\"");
    process.stdout.?.close(io);
    process.stdout = null;
    process.stdin.?.close(io);
    process.stdin = null;
    defer process.kill(io);

    var waited: usize = 0;
    while (waited < 2000) : (waited += 50) {
        const found = try std.process.run(
            testing.allocator,
            io,
            .{ .argv = &.{ "/usr/bin/pgrep", "-f", "jig-test-input-closed" } },
        );
        testing.allocator.free(found.stderr);
        testing.allocator.free(found.stdout);
        if (found.stdout.len == 0) return;
        try Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    return error.TestUnexpectedResult;
}

test "a log message of the sandbox gives the process, the operation, the target and the call of its tag" {
    const found = parse("Sandbox: touch(28385) deny(1) file-write-create /tmp/a b/x\njig-77-12", 77).?;
    try testing.expectEqual(@as(u64, 12), found.call);
    try testing.expectEqualStrings("touch", found.denial.process);
    try testing.expectEqualStrings("file-write-create", found.denial.operation);
    try testing.expectEqualStrings("/tmp/a b/x", found.denial.target);

    const merged = parse("3 duplicate reports for Sandbox: git(1) deny(1) file-read-data /x\njig-77-4", 77).?;
    try testing.expectEqual(@as(u64, 4), merged.call);
    try testing.expectEqualStrings("git", merged.denial.process);

    // Another core, no tag, and no denial.
    try testing.expectEqual(null, parse("Sandbox: touch(1) deny(1) file-write-create /x\njig-78-12", 77));
    try testing.expectEqual(null, parse("Sandbox: touch(1) deny(1) file-write-create /x\njig-777-12", 77));
    try testing.expectEqual(null, parse("Sandbox: touch(1) deny(1) file-write-create /x", 77));
    try testing.expectEqual(null, parse("Sandbox: touch(1) allow file-write-create /x\njig-77-1", 77));
}

test "an oversized log line does not hide the next denial" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const line = "{\"eventMessage\":\"Sandbox: touch(1) deny(1) file-write-create /x\\njig-77-12\"}\n";
    var data: [128 + 1 + line.len]u8 = undefined;
    @memset(data[0..128], 'x');
    @memcpy(data[128..], "\n" ++ line);
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = &data });
    const file = try tmp.dir.openFile(io, "log", .{});
    defer file.close(io);
    var buffer: [line.len]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    var watch: Watch = .{
        .gpa = testing.allocator,
        .io = io,
        .pid = 77,
        .record = .init(testing.allocator, io),
        .process = undefined,
        .stdout = file,
    };
    defer watch.record.deinit();
    watch.readLog(&reader.interface);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const found = try watch.record.take(arena.allocator(), 12);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("/x", found[0].target);
}

test "denial record deduplicates entries and partitions them by call id" {
    var record: Record = .init(testing.allocator, testing.io);
    defer record.deinit();
    const denial: Denial = .{ .process = "touch", .operation = "file-write-create", .target = "/x" };
    record.add(1, denial);
    record.add(1, denial);
    record.add(2, .{ .process = "cat", .operation = "file-read-data", .target = "/y" });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(record.has(1));
    try testing.expect(!record.has(3));
    const first = try record.take(arena, 1);
    try testing.expectEqual(@as(usize, 1), first.len);
    try testing.expectEqualStrings("/x", first[0].target);
    try testing.expectEqual(@as(usize, 0), (try record.take(arena, 1)).len);
    try testing.expectEqualStrings("cat", (try record.take(arena, 2))[0].process);

    // Calls that no one takes make room for newer ones.
    for (0..Record.max_calls + 1) |call| record.add(100 + call, denial);
    try testing.expectEqual(@as(usize, 0), (try record.take(arena, 100)).len);
    try testing.expectEqual(@as(usize, 1), (try record.take(arena, 101)).len);
}

test "a watch whose log ends wakes at once and take does not wait" {
    const io = testing.io;
    var reader = Io.Reader.fixed("");
    var watch: Watch = .{
        .gpa = testing.allocator,
        .io = io,
        .pid = 77,
        .record = .init(testing.allocator, io),
        .process = undefined,
        .stdout = undefined,
    };
    defer watch.record.deinit();
    watch.readLog(&reader);
    try testing.expect(watch.ready.isSet());

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const started = Io.Clock.awake.now(io);
    const found = try watch.take(arena.allocator(), 1, true);
    const elapsed_ms = @divTrunc(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 0), found.len);
    try testing.expect(elapsed_ms < 200);
}
