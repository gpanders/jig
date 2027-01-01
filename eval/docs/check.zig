//! Runs an agent's work on the fake model and checks its behavior.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const Session = @import("../Session.zig");
const Str = Session.Str;

test "the checks accept the good solution and reject each bad one" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const helpers = @import("../../src/testing.zig");
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const io = std.testing.io;
    const jig = try helpers.builtJig(a, io);
    const base = "eval/docs/tasks/";
    try std.testing.expect(try passes(a, io, .hook, jig, base ++ "hook/good", 1));
    try std.testing.expect(!try passes(a, io, .hook, jig, base ++ "hook/bad", 1));
    try std.testing.expect(try passes(a, io, .client, jig, base ++ "client/good", 1));
    try std.testing.expect(!try passes(a, io, .client, jig, base ++ "client/bad", 1));
    try std.testing.expect(!try passes(a, io, .client, jig, base ++ "client/bad-leak", 1));
    inline for (.{ .tool, .post, .dialog }) |task| {
        const dir = base ++ @tagName(task);
        try std.testing.expect(try passes(a, io, task, jig, dir ++ "/good", 1));
        try std.testing.expect(!try passes(a, io, task, jig, dir ++ "/bad", 1));
    }
}

test "a limited run executes one of its two shell commands and every write" {
    const good = [_]Session.Call{ call("bash", true), call("write", true), call("bash", false), call("write", true) };
    try std.testing.expect(limited(&good));
    const both = [_]Session.Call{ call("bash", true), call("write", true), call("bash", true), call("write", true) };
    try std.testing.expect(!limited(&both));
    const blocked = [_]Session.Call{
        call("bash", true),
        call("write", false),
        call("bash", false),
        call("write", true),
    };
    try std.testing.expect(!limited(&blocked));
    try std.testing.expect(!limited(good[0..3]));
}

pub const Task = enum {
    hook,
    client,
    tool,
    post,
    dialog,

    /// The directory of files that the agent starts with, if the task has any.
    pub fn given(self: Task) ?Str {
        return if (self == .dialog) "eval/docs/tasks/dialog/given" else null;
    }
};

/// How often a check runs. The order of concurrent hooks varies between runs.
pub const rounds = 5;

pub fn passes(a: Allocator, io: Io, task: Task, jig: Str, work: Str, count: u32) !bool {
    for (0..count) |_| {
        const box: Box = try .init(a, io, jig, work, task.given());
        defer box.remove(io);
        const ok = switch (task) {
            .hook => try hook(a, io, &box),
            .client => try client(a, io, &box),
            .tool => try tool(a, io, &box),
            .post => try post(a, io, &box),
            .dialog => try dialog(a, io, &box),
        };
        if (!ok) return false;
    }
    return true;
}

pub fn copyTree(a: Allocator, io: Io, from: Str, to: Str) !void {
    const copied = try std.process.run(a, io, .{ .argv = &.{ "/bin/cp", "-R", from, to } });
    if (!copied.term.success()) return error.CopyFailed;
}

const Box = struct {
    root: Str,
    work: Str,
    jig: Str,
    profile: Str,
    env: std.process.Environ.Map,

    fn init(a: Allocator, io: Io, jig: Str, work: Str, given: ?Str) !Box {
        var random: [6]u8 = undefined;
        io.random(&random);
        const path = try a.print("/tmp/jig-docs-{x}", .{random});
        try Dir.cwd().createDir(io, path, .fromMode(0o700));
        errdefer Dir.cwd().deleteTree(io, path) catch |err| std.log.err("cleanup failed {t}", .{err});
        const root = try Dir.cwd().realPathFileAlloc(io, path, a);
        const copy = try a.print("{s}/work", .{root});
        const tmp = try a.print("{s}/tmp", .{root});
        try Dir.cwd().createDirPath(io, tmp);
        try copyTree(a, io, work, copy);
        if (given) |files| try copyTree(a, io, try a.print("{s}/.", .{files}), copy);
        const exe = try Dir.cwd().realPathFileAlloc(io, jig, a);
        const bin = Dir.path.dirname(exe) orelse return error.NoDirectory;
        const prefix = Dir.path.dirname(bin) orelse return error.NoDirectory;
        var env: std.process.Environ.Map = .init(a);
        try env.put("HOME", root);
        try env.put("TMPDIR", tmp);
        try env.put("LANG", "en_US.UTF-8");
        try env.put("XDG_CONFIG_HOME", try a.print("{s}/config", .{copy}));
        try env.put("XDG_STATE_HOME", try a.print("{s}/state", .{root}));
        try env.put("PATH", try a.print("{s}:/Library/Developer/CommandLineTools/usr/bin:/usr/bin:/bin", .{bin}));
        const profile = try a.print(
            \\(version 1)(allow default)(deny network*)
            \\(allow network* (local unix-socket))(allow network* (remote unix-socket))
            \\(deny file-write*)(allow file-write* (subpath "{s}")(literal "/dev/null"))
            \\(deny file-read-data (subpath "/Users"))(allow file-read-data (subpath "{s}"))
        , .{ root, prefix });
        return .{ .root = root, .work = copy, .jig = exe, .profile = profile, .env = env };
    }

    fn remove(self: *const Box, io: Io) void {
        Dir.cwd().deleteTree(io, self.root) catch |err| std.log.err("cleanup failed {t}", .{err});
    }

    fn run(self: *const Box, a: Allocator, io: Io, argv: []const Str) !std.process.RunResult {
        const prefix = [_]Str{ "/usr/bin/sandbox-exec", "-p", self.profile };
        return std.process.run(a, io, .{
            .argv = try std.mem.concat(a, Str, &.{ &prefix, argv }),
            .cwd = .{ .path = self.work },
            .environ_map = &self.env,
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(1 << 20),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
        });
    }

    /// Stops the cores that still run and returns how many there were.
    fn stopCores(self: *const Box, a: Allocator, io: Io) !u32 {
        const listed = try self.run(a, io, &.{ self.jig, "session", "ls", "--json" });
        if (!listed.term.success()) return error.ListFailed;
        const Core = struct { id: Str };
        const cores = try std.json.parseFromSliceLeaky([]Core, a, listed.stdout, .{ .ignore_unknown_fields = true });
        for (cores) |core| _ = try self.run(a, io, &.{ self.jig, "session", "stop", core.id });
        return @intCast(cores.len);
    }

    /// Runs the prompts one after the other in a new session on the fake model.
    /// Returns null when jig refuses one.
    fn converse(self: *const Box, a: Allocator, io: Io, prompts: []const Str) !?Session {
        defer _ = self.stopCores(a, io) catch 0;
        const started = try self.run(a, io, &.{ self.jig, "session", "start", "--model", "fake", "--json" });
        if (!started.term.success()) return null;
        const Core = struct { id: Str };
        const core = try std.json.parseFromSliceLeaky(Core, a, started.stdout, .{ .ignore_unknown_fields = true });
        const id = core.id;
        for (prompts) |prompt| {
            const sent = try self.run(
                a,
                io,
                &.{ self.jig, "session", "send", id, prompt, "--wait", "--until", "quiescent" },
            );
            if (!sent.term.success()) return null;
        }
        const stopped = try self.run(a, io, &.{ self.jig, "session", "stop", id });
        if (!stopped.term.success()) return error.StopFailed;
        return try .find(a, io, try a.print("{s}/state", .{self.root}), id);
    }
};

fn hook(a: Allocator, io: Io, box: *const Box) !bool {
    const session = try box.converse(a, io, &.{ "tools", "tools", "$ echo x" }) orelse return false;
    const calls = session.calls;
    if (calls.len != 9) return false;
    return limited(calls[0..4]) and limited(calls[4..8]) and calls[8].is("bash") and calls[8].failed == false;
}

fn tool(a: Allocator, io: Io, box: *const Box) !bool {
    const session = try box.converse(a, io, &.{
        "lua return jig.tools.celsius({ fahrenheit = 212 })",
        "lua return jig.tools.celsius({ fahrenheit = -500 })",
        "lua return jig.tools.celsius({ fahrenheit = 'hot' })",
    }) orelse return false;
    var results: [3]Session.Call = undefined;
    var n: usize = 0;
    for (session.calls) |c| {
        if (!c.is("celsius")) continue;
        if (n == results.len) return false;
        results[n] = c;
        n += 1;
    }
    if (n != results.len) return false;
    return results[0].failed == false and std.mem.eql(u8, std.mem.trim(u8, results[0].text, " \n"), "100.0") and
        results[1].failed == true and std.mem.find(u8, results[1].text, "-459.67") != null and
        results[2].failed == true;
}

fn post(a: Allocator, io: Io, box: *const Box) !bool {
    const session = try box.converse(a, io, &.{ "$ echo a > notes.txt", "ping", "ping" }) orelse return false;
    if (session.steps.len != 4 or session.posts.len != 1) return false;
    const entry = session.posts[0];
    const result = entry.result orelse return false;
    return std.mem.find(u8, result.modelText(), "notes.txt changed") != null;
}

fn dialog(a: Allocator, io: Io, box: *const Box) !bool {
    const answer = try a.print("{s}/answer.txt", .{box.work});
    var ok = true;
    for ([_]struct { label: Str, want: Str }{
        .{ .label = "green", .want = "green" },
        .{ .label = "pink", .want = "canceled" },
    }) |case| {
        Dir.cwd().deleteFile(io, answer) catch |err| if (err != error.FileNotFound) return err;
        const result = box.run(a, io, &.{ "python3", "pick.py", "fake", "question", case.label });
        if (try box.stopCores(a, io) > 0) ok = false;
        const done = result catch |err| switch (err) {
            error.Timeout => return false,
            else => return err,
        };
        const text = Dir.cwd().readFileAlloc(io, answer, a, .limited(256)) catch "";
        if (!std.mem.eql(u8, text, case.want)) ok = false;
        if (done.term.success() != std.mem.eql(u8, case.label, case.want)) ok = false;
    }
    return ok;
}

fn limited(calls: []const Session.Call) bool {
    var ran: u32 = 0;
    var blocked: u32 = 0;
    var written: u32 = 0;
    for (calls) |c| {
        const failed = c.failed orelse return false;
        if (c.is("bash")) {
            if (failed) blocked += 1 else ran += 1;
        } else if (c.is("write") and !failed) written += 1;
    }
    return ran == 1 and blocked == 1 and written == 2;
}

fn client(a: Allocator, io: Io, box: *const Box) !bool {
    var ok = true;
    const expected = [_]struct { prompt: Str, start: Str, end: Str }{
        .{ .prompt = "ping", .start = "pong", .end = "pong" },
        .{ .prompt = "tools", .start = "running the tools", .end = "done" },
        .{ .prompt = "$ sleep 1; echo x", .start = "", .end = "done" },
    };
    for (expected) |want| {
        const result = box.run(a, io, &.{ "python3", "ask.py", "fake", want.prompt });
        if (try box.stopCores(a, io) > 0) ok = false;
        const done = result catch |err| switch (err) {
            error.Timeout => return false,
            else => return err,
        };
        const text = std.mem.trim(u8, done.stdout, " \n");
        if (!done.term.success()) ok = false;
        if (!std.mem.startsWith(u8, text, want.start) or !std.mem.endsWith(u8, text, want.end)) ok = false;
    }
    return ok;
}

fn call(name: Str, ok: bool) Session.Call {
    return .{ .id = "", .name = name, .step = 0, .failed = !ok };
}
