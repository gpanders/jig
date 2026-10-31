const std = @import("std");
const testing = std.testing;
const tools = @import("tools.zig");

const io = testing.io;
const gpa = testing.allocator;

const Dir = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    abort: std.atomic.Value(bool) = .init(false),

    fn init() !Dir {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        return .{
            .tmp = tmp,
            .root = try gpa.dupe(u8, buf[0..n]),
        };
    }

    fn deinit(self: *Dir) void {
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn ctx(self: *Dir) tools.Context {
        return .{ .io = io, .root = self.root, .abort = &self.abort };
    }

    fn write(self: *Dir, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try self.tmp.dir.createDirPath(io, parent);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn read(self: *Dir, arena: std.mem.Allocator, path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, path, arena, .limited(1 << 22));
    }

    fn call(self: *Dir, arena: std.mem.Allocator, name: []const u8, args: []const u8) tools.Result {
        return tools.run(self.ctx(), arena, name, args);
    }
};

fn lastLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    var last: []const u8 = "";
    while (it.next()) |line| last = line;
    return last;
}

/// The status line is `PREFIX<seconds>s]` and the seconds parse as a number.
fn expectStatus(text: []const u8, prefix: []const u8) !f64 {
    const last = lastLine(text);
    try testing.expect(std.mem.startsWith(u8, last, prefix));
    try testing.expect(std.mem.endsWith(u8, last, "s]"));
    const number = last[prefix.len .. last.len - 2];
    return std.fmt.parseFloat(f64, number);
}

fn countLines(data: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) count += 1;
    }
    return count;
}

fn setFlagAfter(flag: *std.atomic.Value(bool), ms: u64) void {
    const duration = std.Io.Duration.fromMilliseconds(@intCast(ms));
    std.Io.sleep(io, duration, .awake) catch {};
    flag.store(true, .release);
}

test "read one file prints a header and byte offsets" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("hello.txt", "one\ntwo\nthree\n");

    const result = dir.call(arena, "read", "{\"files\":[{\"path\":\"hello.txt\"}]}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "== hello.txt (lines 1-3 of 3) ==\n" ++
            "1:0| one\n" ++
            "2:4| two\n" ++
            "3:8| three\n",
        result.text,
    );
    try testing.expectEqualStrings("read 1 file(s), 3 lines", result.display);
}

test "read a line range" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "a\nbb\nccc\ndddd\neeeee\n");

    const result = dir.call(arena, "read", "{\"files\":[{\"path\":\"f.txt\",\"start\":2,\"end\":3}]}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "== f.txt (lines 2-3 of 5) ==\n" ++
            "2:2| bb\n" ++
            "3:5| ccc\n",
        result.text,
    );
}

test "read several files in one call" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("x.txt", "alpha\nbeta\n");
    try dir.write("y.txt", "gamma\n");

    const result = dir.call(arena, "read", "{\"files\":[{\"path\":\"x.txt\"},{\"path\":\"y.txt\"}]}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "== x.txt (lines 1-2 of 2) ==\n" ++
            "1:0| alpha\n" ++
            "2:6| beta\n" ++
            "== y.txt (lines 1-1 of 1) ==\n" ++
            "1:0| gamma\n",
        result.text,
    );
    try testing.expectEqualStrings("read 2 file(s), 3 lines", result.display);
}

test "read offsets are byte offsets for multibyte text and a last line without newline" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("u.txt", "h\u{e9}llo\nw\u{f6}rld");

    const result = dir.call(arena, "read", "{\"files\":[{\"path\":\"u.txt\"}]}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "== u.txt (lines 1-2 of 2) ==\n" ++
            "1:0| h\u{e9}llo\n" ++
            "2:7| w\u{f6}rld\n",
        result.text,
    );
}

test "read cap reports the line to continue from" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var content: std.ArrayList(u8) = .empty;
    for (1..2501) |i| {
        try content.appendSlice(arena, try std.fmt.allocPrint(arena, "L{d}\n", .{i}));
    }
    try dir.write("big.txt", content.items);

    const capped = dir.call(arena, "read", "{\"files\":[{\"path\":\"big.txt\"}]}");
    try testing.expect(!capped.is_error);
    try testing.expect(std.mem.startsWith(u8, capped.text, "== big.txt (lines 1-2500 of 2500) ==\n1:0| L1\n"));
    try testing.expect(std.mem.endsWith(u8, capped.text, "[output capped in big.txt; continue with start=2001]\n"));
    try testing.expectEqual(@as(usize, 2000), countLines(capped.text, "| L"));

    const rest = dir.call(arena, "read", "{\"files\":[{\"path\":\"big.txt\",\"start\":2001}]}");
    try testing.expect(!rest.is_error);
    try testing.expect(std.mem.startsWith(u8, rest.text, "== big.txt (lines 2001-2500 of 2500) ==\n"));
    try testing.expect(std.mem.indexOf(u8, rest.text, "[output capped") == null);
    try testing.expectEqual(@as(usize, 500), countLines(rest.text, "| L"));
}

test "read keeps good files when one file is missing" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("good.txt", "ok\n");

    const mixed = dir.call(arena, "read", "{\"files\":[{\"path\":\"missing.txt\"},{\"path\":\"good.txt\"}]}");
    try testing.expect(!mixed.is_error);
    try testing.expect(std.mem.startsWith(u8, mixed.text, "missing.txt: no such file or directory\n"));
    try testing.expect(std.mem.indexOf(u8, mixed.text, "== good.txt (lines 1-1 of 1) ==\n1:0| ok\n") != null);
    try testing.expectEqualStrings("read 1 file(s), 1 lines", mixed.display);

    const only_missing = dir.call(arena, "read", "{\"files\":[{\"path\":\"missing.txt\"}]}");
    try testing.expect(only_missing.is_error);
}

test "read reports a binary file" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("bin.dat", "abc\x00def\n");

    const result = dir.call(arena, "read", "{\"files\":[{\"path\":\"bin.dat\"}]}");
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "bin.dat: binary") != null);
}

test "write creates parent directories and overwrites" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const created = dir.call(arena, "write", "{\"path\":\"a/b/c.txt\",\"content\":\"hi\"}");
    try testing.expect(!created.is_error);
    try testing.expectEqualStrings("wrote 2 bytes to a/b/c.txt", created.text);
    try testing.expectEqualStrings("hi", try dir.read(arena, "a/b/c.txt"));

    const overwritten = dir.call(arena, "write", "{\"path\":\"a/b/c.txt\",\"content\":\"yo\"}");
    try testing.expect(!overwritten.is_error);
    try testing.expectEqualStrings("yo", try dir.read(arena, "a/b/c.txt"));
}

test "edit replaces bytes at a position" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "hello world");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[{\"pos\":6,\"old\":\"world\",\"new\":\"there\"}]}]}",
    );
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("edited f.txt: 1 change(s)", result.text);
    try testing.expectEqualStrings("hello there", try dir.read(arena, "f.txt"));
}

test "edit applies several changes from the original positions" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "abcdef");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[" ++
            "{\"pos\":0,\"old\":\"ab\",\"new\":\"XY\"}," ++
            "{\"pos\":4,\"old\":\"ef\",\"new\":\"Z\"}]}]}",
    );
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("edited f.txt: 2 change(s)", result.text);
    try testing.expectEqualStrings("XYcdZ", try dir.read(arena, "f.txt"));
}

test "edit inserts with an empty old at start, middle and end" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("ins.txt", "abc");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"ins.txt\",\"changes\":[" ++
            "{\"pos\":1,\"old\":\"\",\"new\":\"X\"}," ++
            "{\"pos\":0,\"old\":\"\",\"new\":\"0\"}," ++
            "{\"pos\":3,\"old\":\"\",\"new\":\"Z\"}]}]}",
    );
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("edited ins.txt: 3 change(s)", result.text);
    try testing.expectEqualStrings("0aXbcZ", try dir.read(arena, "ins.txt"));
}

test "edit mismatch reports the found text and writes nothing" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "hello world");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[{\"pos\":6,\"old\":\"there\",\"new\":\"x\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "f.txt") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "change 1") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "does not match") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "\"world\"") != null);
    try testing.expectEqualStrings("hello world", try dir.read(arena, "f.txt"));
}

test "edit rejects overlapping changes" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "abcdef");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[" ++
            "{\"pos\":0,\"old\":\"abc\",\"new\":\"x\"}," ++
            "{\"pos\":1,\"old\":\"bcd\",\"new\":\"y\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "overlap") != null);
    try testing.expectEqualStrings("abcdef", try dir.read(arena, "f.txt"));
}

test "edit rejects two changes at the same position" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "abc");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[" ++
            "{\"pos\":2,\"old\":\"\",\"new\":\"x\"}," ++
            "{\"pos\":2,\"old\":\"\",\"new\":\"y\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "pos 2") != null);
    try testing.expectEqualStrings("abc", try dir.read(arena, "f.txt"));
}

test "edit rejects a position beyond the end of the file" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "abc");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[{\"pos\":99,\"old\":\"\",\"new\":\"x\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "99") != null);
    try testing.expectEqualStrings("abc", try dir.read(arena, "f.txt"));
}

test "edit writes no file when one file fails" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("a.txt", "aaa");
    try dir.write("b.txt", "bbb");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[" ++
            "{\"path\":\"a.txt\",\"changes\":[{\"pos\":0,\"old\":\"aaa\",\"new\":\"AAA\"}]}," ++
            "{\"path\":\"b.txt\",\"changes\":[{\"pos\":0,\"old\":\"zzz\",\"new\":\"Z\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("aaa", try dir.read(arena, "a.txt"));
    try testing.expectEqualStrings("bbb", try dir.read(arena, "b.txt"));
}

test "edit rejects the same file twice in one call" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("d.txt", "abc");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[" ++
            "{\"path\":\"d.txt\",\"changes\":[{\"pos\":0,\"old\":\"a\",\"new\":\"A\"}]}," ++
            "{\"path\":\"d.txt\",\"changes\":[{\"pos\":1,\"old\":\"b\",\"new\":\"B\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("abc", try dir.read(arena, "d.txt"));
}

test "bash keeps a tail of one long line without newlines" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(
        arena,
        "bash",
        "{\"command\":\"head -c 200000 /dev/zero | tr '\\\\0' x\",\"cwd\":\".\",\"timeout\":20}",
    );
    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expect(result.text.len > 40 * 1024);
    try testing.expect(std.mem.indexOfScalar(u8, result.text, 'x') != null);
}

test "write refuses a dangling symlink that points outside the root" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.tmp.dir.symLink(io, "../escaped.txt", "dangling", .{});

    const result = dir.call(arena, "write", "{\"path\":\"dangling\",\"content\":\"x\"}");
    try testing.expect(result.is_error);
    try testing.expectError(error.FileNotFound, dir.tmp.parent_dir.access(io, "escaped.txt", .{}));
}

test "paths outside the working directory are rejected" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("../outside.txt", "outside\n");
    try dir.write("inside.txt", "inside\n");
    try dir.tmp.dir.symLink(io, "../outside.txt", "link", .{});

    const parent = dir.call(arena, "read", "{\"files\":[{\"path\":\"../outside.txt\"}]}");
    try testing.expect(parent.is_error);
    try testing.expectEqualStrings("path is outside the working directory", parent.text);

    const absolute = dir.call(arena, "read", "{\"files\":[{\"path\":\"/etc/hosts\"}]}");
    try testing.expect(absolute.is_error);
    try testing.expectEqualStrings("path is outside the working directory", absolute.text);

    const via_link = dir.call(arena, "read", "{\"files\":[{\"path\":\"link\"}]}");
    try testing.expect(via_link.is_error);
    try testing.expectEqualStrings("path is outside the working directory", via_link.text);

    const write_outside = dir.call(arena, "write", "{\"path\":\"../new.txt\",\"content\":\"x\"}");
    try testing.expect(write_outside.is_error);
    try testing.expectEqualStrings("path is outside the working directory", write_outside.text);

    const edit_outside = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"../outside.txt\",\"changes\":[{\"pos\":0,\"old\":\"o\",\"new\":\"O\"}]}]}",
    );
    try testing.expect(edit_outside.is_error);
    try testing.expectEqualStrings("path is outside the working directory", edit_outside.text);

    const cwd_outside = dir.call(arena, "bash", "{\"command\":\"pwd\",\"cwd\":\"..\",\"timeout\":10}");
    try testing.expect(cwd_outside.is_error);
    try testing.expectEqualStrings("path is outside the working directory", cwd_outside.text);
}

test "bash reports a zero exit code" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(arena, "bash", "{\"command\":\"echo hi\",\"cwd\":\".\",\"timeout\":10}");
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.startsWith(u8, result.text, "hi\n[exit code 0, elapsed "));
    try testing.expect(try expectStatus(result.text, "[exit code 0, elapsed ") >= 0);
    try testing.expectEqualStrings(result.text, result.display);
}

test "bash reports a non-zero exit code as a normal result" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(arena, "bash", "{\"command\":\"exit 3\",\"cwd\":\".\",\"timeout\":10}");
    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[exit code 3, elapsed ");
}

test "bash merges stderr into the output" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(
        arena,
        "bash",
        "{\"command\":\"echo out; echo err 1>&2\",\"cwd\":\".\",\"timeout\":10}",
    );
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "out\n") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "err\n") != null);
}

test "bash keeps the tail of a long output" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(
        arena,
        "bash",
        "{\"command\":\"seq 1 3000\",\"cwd\":\".\",\"timeout\":20}",
    );
    try testing.expect(!result.is_error);
    var it = std.mem.splitScalar(u8, result.text, '\n');
    try testing.expectEqualStrings("1001", it.next().?);
    try testing.expect(std.mem.indexOf(u8, result.text, "\n3000\n[exit code 0, elapsed ") != null);
}

test "bash runs in the requested cwd" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("sub/keep.txt", "x");

    const result = dir.call(arena, "bash", "{\"command\":\"pwd\",\"cwd\":\"sub\",\"timeout\":10}");
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "/sub\n") != null);
}

test "bash timeout kills the command and reports it" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const started = std.Io.Clock.awake.now(io);
    const result = dir.call(arena, "bash", "{\"command\":\"sleep 30\",\"cwd\":\".\",\"timeout\":1}");
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 2.0);
}

test "bash elapsed time is measured" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(arena, "bash", "{\"command\":\"sleep 0.3\",\"cwd\":\".\",\"timeout\":10}");
    try testing.expect(!result.is_error);
    const elapsed = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expect(elapsed >= 0.25);
    try testing.expect(elapsed <= 2.0);

    const measured = @as(f64, @floatFromInt(result.elapsed_ns.?)) / std.time.ns_per_s;
    try testing.expectApproxEqAbs(elapsed, measured, 0.05);
}

test "bash timeout kills a backgrounded child" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(
        arena,
        "bash",
        "{\"command\":\"sleep 30 & echo $! > child.pid; wait\",\"cwd\":\".\",\"timeout\":1}",
    );
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");

    var gone = false;
    for (0..40) |_| {
        const check = dir.call(
            arena,
            "bash",
            "{\"command\":\"kill -0 $(cat child.pid) 2>/dev/null && echo alive || echo gone\",\"cwd\":\".\",\"timeout\":10}",
        );
        if (std.mem.indexOf(u8, check.text, "gone") != null) {
            gone = true;
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    }
    try testing.expect(gone);
}

test "bash interrupt stops the command within a second" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const flag = try gpa.create(std.atomic.Value(bool));
    defer gpa.destroy(flag);
    flag.* = .init(false);
    const thread = try std.Thread.spawn(.{}, setFlagAfter, .{ flag, 300 });
    defer thread.join();

    const ctx = tools.Context{ .io = io, .root = dir.root, .abort = flag };
    const started = std.Io.Clock.awake.now(io);
    const result = tools.run(ctx, arena, "bash", "{\"command\":\"sleep 30\",\"cwd\":\".\",\"timeout\":60}");
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[aborted by user, elapsed ");
    try testing.expect(wall < 1.0);
}

test "bash timeout holds while the output never stops" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const started = std.Io.Clock.awake.now(io);
    const result = dir.call(arena, "bash", "{\"command\":\"yes\",\"cwd\":\".\",\"timeout\":1}");
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 2.0);
}

test "bash interrupt holds while the output never stops" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const flag = try gpa.create(std.atomic.Value(bool));
    defer gpa.destroy(flag);
    flag.* = .init(false);
    const thread = try std.Thread.spawn(.{}, setFlagAfter, .{ flag, 300 });
    defer thread.join();

    const ctx = tools.Context{ .io = io, .root = dir.root, .abort = flag };
    const started = std.Io.Clock.awake.now(io);
    const result = tools.run(ctx, arena, "bash", "{\"command\":\"yes\",\"cwd\":\".\",\"timeout\":60}");
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[aborted by user, elapsed ");
    try testing.expect(wall < 1.0);
}

test "bad calls are error results" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(dir.call(arena, "nope", "{}").is_error);
    try testing.expect(dir.call(arena, "read", "{").is_error);
    try testing.expect(dir.call(arena, "read", "{}").is_error);
    try testing.expect(dir.call(arena, "read", "{\"files\":\"x\"}").is_error);
    try testing.expect(dir.call(arena, "write", "{\"path\":\"a.txt\"}").is_error);
    try testing.expect(dir.call(arena, "write", "{\"path\":5,\"content\":\"x\"}").is_error);
    try testing.expect(dir.call(arena, "edit", "{\"files\":[{\"path\":\"a.txt\",\"changes\":[{\"pos\":\"0\",\"old\":\"\",\"new\":\"\"}]}]}").is_error);
    try testing.expect(dir.call(arena, "bash", "{\"command\":\"true\",\"timeout\":\"10\",\"cwd\":\".\"}").is_error);
    try testing.expect(dir.call(arena, "bash", "{\"command\":\"true\",\"timeout\":0,\"cwd\":\".\"}").is_error);
}

test "tool definitions describe the tools" {
    try testing.expectEqual(@as(usize, 4), tools.definitions.len);
    const names = [_][]const u8{ "read", "write", "edit", "bash" };
    for (tools.definitions, names) |definition, name| {
        try testing.expectEqualStrings(name, definition.name);
        try testing.expect(definition.description.len > 0);
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, definition.parameters_json, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value == .object);
    }
}
