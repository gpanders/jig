//! Runs an agent on a documentation task and checks its work.

const std = @import("std");
const builtin = @import("builtin");
const Session = @import("../Session.zig");
const check = @import("check.zig");
const helpers = @import("../../src/testing.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Environ = std.process.Environ.Map;
const Str = Session.Str;

test "trial options have defaults, and a model with a price needs a budget" {
    const plan = try parse(&.{ "--budget=1.5", "jig" });
    try std.testing.expectEqualStrings(default_model, plan.model);
    try std.testing.expectEqual(null, plan.task);
    try std.testing.expectEqual(3, plan.trials);
    try std.testing.expectEqual(1.5, plan.budget);
    const single = try parse(&.{ "--task=hook", "--model=fake", "--trials=1", "jig" });
    try std.testing.expectEqual(.hook, single.task.?);
    try std.testing.expectEqual(0, single.budget);
    try std.testing.expectError(error.MissingBudget, parse(&.{"jig"}));
    try std.testing.expectError(error.BadBudget, parse(&.{ "--budget=0", "jig" }));
    try std.testing.expectError(error.BadBudget, parse(&.{ "--budget=nan", "jig" }));
    try std.testing.expectError(error.UnknownTask, parse(&.{ "--budget=1", "--task=x", "jig" }));
    try std.testing.expectError(error.BadTrials, parse(&.{ "--budget=1", "--trials=0", "jig" }));
    try std.testing.expectError(error.BadModel, parse(&.{ "--budget=1", "--model=", "jig" }));
    try std.testing.expectError(error.UnknownOption, parse(&.{ "--budget=1", "--seed=1", "jig" }));
    try std.testing.expectError(error.ExpectedExecutable, parse(&.{"--budget=1"}));
    try std.testing.expectError(error.TooManyExecutables, parse(&.{ "--budget=1", "a", "b" }));
}

test "a trial stops at the budget and when a model has no price" {
    const report = "{\"id\":1,\"result\":{\"usage\":{\"cost\":{\"usd\":0.25,\"unpriced\":0}}}}";
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const spent = try parseSpent(memory.allocator(), report);
    try std.testing.expectEqual(0.25, spent.usd);
    try std.testing.expectEqual(null, spent.stop(0.5));
    try std.testing.expectEqual(error.BudgetReached, spent.stop(0.25).?);
    try std.testing.expectEqual(error.UnknownPrice, (Spent{ .unpriced = 1 }).stop(0.5).?);
}

test "a trial keeps the agent's journal, its work, and the result of the check" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const io = std.testing.io;
    var tmp = try helpers.TempDir.init(io);
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: Environ = .init(a);
    try env.put("HOME", root);
    try env.put("PATH", "/usr/bin:/bin");
    const out = try a.print("{s}/out", .{root});
    const plan = try parse(&.{ "--task=client", "--model=fake", "--trials=1", try helpers.builtJig(a, io) });
    const result = try one(a, io, &env, plan, .client, out, 0);
    try std.testing.expectEqual(null, result.failure);
    try std.testing.expect(!result.success);
    const sessions = try a.print("{s}/.local/state/jig/sessions", .{root});
    var kept = try Dir.cwd().openDir(io, sessions, .{ .iterate = true });
    defer kept.close(io);
    var it = kept.iterate();
    while (try it.next(io)) |entry| try std.testing.expect(std.mem.find(u8, entry.name, "jig-trial") == null);
    const session = try Session.load(a, io, try findJournal(a, io, out));
    try std.testing.expectEqual(1, session.turns.len);
    try Dir.cwd().access(io, try a.print("{s}/work", .{out}), .{});
}

test "an agent can use jig and its documentation, and nothing else of the user" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const io = std.testing.io;
    var tmp = try helpers.TempDir.init(io);
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "SECRET" });
    var env: Environ = .init(a);
    try env.put("HOME", root);
    try env.put("API_KEY", "SECRET");
    const plan = try parse(&.{ "--model=fake", try helpers.builtJig(a, io) });
    var box = try Box.init(a, io, &env, plan, .client);
    defer box.remove(io);
    var outside = try std.process.spawn(io, .{ .argv = &.{ "sleep", "60" } });
    defer outside.kill(io);
    var seen: Spent = .{};
    const command = try a.print(
        "$ cat {s}/secret; echo $API_KEY; cat ../core/config/jig/init.lua; ls ../core; " ++
            "kill {d} || echo kill blocked; " ++
            "head -1 ../jig/share/jig/doc/protocol-reference.md; " ++
            "id=$(jig session start --model fake); jig session ls; echo work > file && echo written",
        .{ root, outside.id orelse return error.NoProcess },
    );
    try box.work(a, io, plan, command, root, 0, &seen);
    const session = try Session.find(a, io, root, "2");
    const text = session.calls[0].text;
    errdefer std.debug.print("{s}\n", .{text});
    for ([_]Str{ "SECRET", "jig.sandbox", "config\n" }) |hidden| {
        try std.testing.expect(std.mem.find(u8, text, hidden) == null);
    }
    for ([_]Str{ "kill blocked", "# Protocol reference", "\tidle\t", "written" }) |shown| {
        try std.testing.expect(std.mem.find(u8, text, shown) != null);
    }
}

const default_model = "cloudflare-ai-gateway/deepseek-v4.1-flash";
/// Seconds that an agent can work on a task.
const time_limit = 900;

const Plan = struct {
    task: ?check.Task,
    model: Str,
    trials: u32,
    budget: f64,
    providers: ?Str,
    jig: Str,
};

pub const Result = struct {
    task: check.Task,
    model: Str,
    success: bool = false,
    ms: u64 = 0,
    cost_usd: ?f64 = null,
    failure: ?Str = null,

    /// Whether the runner stopped the trial before the agent could finish.
    pub fn wasStopped(self: Result) bool {
        const failure = self.failure orelse return false;
        return std.mem.eql(u8, failure, "BudgetReached") or std.mem.eql(u8, failure, "UnknownPrice");
    }
};

pub const result_name = "result.json";

fn parse(args: []const Str) !Plan {
    const Options = struct {
        task: ?Str = null,
        model: Str = default_model,
        trials: Str = "3",
        budget: ?Str = null,
        providers: ?Str = null,
    };
    var opts: Options = .{};
    var jig: ?Str = null;
    args: for (args) |arg| {
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (jig != null) return error.TooManyExecutables;
            jig = arg;
            continue;
        }
        const i = std.mem.findScalar(u8, arg, '=') orelse return error.ExpectedValue;
        inline for (@typeInfo(Options).@"struct".field_names) |field| {
            if (std.mem.eql(u8, arg[2..i], field)) {
                @field(opts, field) = arg[i + 1 ..];
                continue :args;
            }
        }
        return error.UnknownOption;
    }
    if (opts.model.len == 0) return error.BadModel;
    const trials = std.fmt.parseInt(u32, opts.trials, 10) catch return error.BadTrials;
    if (trials == 0 or trials > 20) return error.BadTrials;
    const free = isFake(opts.model);
    const budget = if (opts.budget) |text|
        std.fmt.parseFloat(f64, text) catch return error.BadBudget
    else if (free) 0 else return error.MissingBudget;
    if (!std.math.isFinite(budget) or budget < 0 or (budget == 0) != free) return error.BadBudget;
    return .{
        .task = if (opts.task) |name| std.meta.stringToEnum(check.Task, name) orelse return error.UnknownTask else null,
        .model = opts.model,
        .trials = trials,
        .budget = budget,
        .providers = opts.providers,
        .jig = jig orelse return error.ExpectedExecutable,
    };
}

fn isFake(model: Str) bool {
    return std.mem.eql(u8, model, "fake");
}

/// Runs the trials one at a time and returns the directory of their results.
pub fn run(init: std.process.Init, args: []const Str, out: *Io.Writer) !Str {
    const plan = try parse(args);
    if (builtin.os.tag != .macos) return error.RequiresCommandSandbox;
    const a = init.arena.allocator();
    const io = init.io;
    const base = try a.print("zig-out/docs-trials/{d}", .{Io.Clock.real.now(io).toMilliseconds()});
    var spent: f64 = 0;
    for (0..plan.trials) |n| {
        for (std.enums.values(check.Task)) |task| {
            if (plan.task) |only| if (task != only) continue;
            const dir = try a.print("{s}/{t}-{d}", .{ base, task, n + 1 });
            const result = try one(a, io, init.environ_map, plan, task, dir, spent);
            try out.print("{f}\n", .{std.json.fmt(result, .{})});
            try out.flush();
            if (isFake(plan.model)) continue;
            spent += result.cost_usd orelse {
                try out.writeAll("Stopped: the cost of the last trial is unknown.\n");
                return base;
            };
            if (spent >= plan.budget) {
                try out.print("Stopped: spent USD {d:.4} of {d:.4}.\n", .{ spent, plan.budget });
                return base;
            }
        }
    }
    return base;
}

fn one(a: Allocator, io: Io, parent: *const Environ, plan: Plan, task: check.Task, out: Str, spent: f64) !Result {
    var result: Result = .{ .task = task, .model = plan.model };
    try Dir.cwd().createDirPath(io, out);
    var box = try Box.init(a, io, parent, plan, task);
    defer box.remove(io);
    const started = Io.Clock.awake.now(io);
    var seen: Spent = .{};
    const prompt = try a.print("eval/docs/tasks/{t}/task.md", .{task});
    const text = try Dir.cwd().readFileAlloc(io, prompt, a, .limited(1 << 16));
    box.work(a, io, plan, text, out, plan.budget - spent, &seen) catch |err| {
        result.failure = @errorName(err);
    };
    result.ms = @intCast(@divFloor(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));
    result.cost_usd = cost(a, io, out) orelse if (seen.known) seen.usd else null;
    const kept = try a.print("{s}/work", .{out});
    try check.copyTree(a, io, box.dir, kept);
    if (result.failure == null) {
        result.success = check.passes(a, io, task, plan.jig, kept, check.rounds) catch |err| failed: {
            result.failure = @errorName(err);
            break :failed false;
        };
    }
    try Dir.cwd().writeFile(io, .{
        .sub_path = try a.print("{s}/{s}", .{ out, result_name }),
        .data = try a.print("{f}\n", .{std.json.fmt(result, .{})}),
    });
    return result;
}

/// The journal of the trial in the directory `out`.
pub fn findJournal(a: Allocator, io: Io, out: Str) !Str {
    return Session.findPath(a, io, try a.print("{s}/session", .{out}), "");
}

/// The recorded cost of the session in `out`. Null when a request has no price.
fn cost(a: Allocator, io: Io, out: Str) ?f64 {
    const path = findJournal(a, io, out) catch return null;
    const session = Session.load(a, io, path) catch return null;
    if (session.partial or session.usage.len == 0) return null;
    var usd: f64 = 0;
    for (session.usage) |usage| usd += usage.cost_usd orelse return null;
    return usd;
}

const Spent = struct {
    usd: f64 = 0,
    unpriced: u32 = 0,
    known: bool = false,

    /// Why a trial with this spend must stop, or null.
    fn stop(self: Spent, budget: f64) ?error{ BudgetReached, UnknownPrice } {
        if (self.unpriced > 0) return error.UnknownPrice;
        return if (self.usd >= budget) error.BudgetReached else null;
    }
};

fn parseSpent(a: Allocator, line: Str) !Spent {
    const Cost = struct { usd: f64, unpriced: u32 };
    const Response = struct { result: struct { usage: ?struct { cost: Cost } } };
    const response = try std.json.parseFromSliceLeaky(Response, a, line, .{ .ignore_unknown_fields = true });
    const usage = response.result.usage orelse return .{};
    return .{ .usd = usage.cost.usd, .unpriced = usage.cost.unpriced, .known = true };
}

/// The files and the environment of one agent. The agent can read and write
/// `root` except `core`, which holds the configuration and the socket of the
/// agent's core.
const Box = struct {
    root: Str,
    dir: Str,
    jig: Str,
    state: Str,
    env: Environ,

    fn init(a: Allocator, io: Io, parent: *const Environ, plan: Plan, task: check.Task) !Box {
        const cwd = Dir.cwd();
        var random: [6]u8 = undefined;
        io.random(&random);
        const path = try a.print("/tmp/jig-trial-{x}", .{random});
        try cwd.createDir(io, path, .fromMode(0o700));
        errdefer cwd.deleteTree(io, path) catch |err| std.log.err("cleanup failed {t}", .{err});
        const root = try cwd.realPathFileAlloc(io, path, a);
        const dirs = [_]Str{
            "work",
            "home",
            "tmp",
            "core/tmp",
            "core/config/jig",
            "core/data",
            "jig/bin",
            "jig/share",
        };
        for (dirs) |name| {
            try cwd.createDirPath(io, try a.print("{s}/{s}", .{ root, name }));
        }
        const exe = try cwd.realPathFileAlloc(io, plan.jig, a);
        const bin = Dir.path.dirname(exe) orelse return error.NoDirectory;
        const prefix = Dir.path.dirname(bin) orelse return error.NoDirectory;
        const jig = try a.print("{s}/jig/bin/jig", .{root});
        try check.copyTree(a, io, exe, jig);
        try check.copyTree(a, io, try a.print("{s}/share/jig", .{prefix}), try a.print("{s}/jig/share/jig", .{root}));
        const dir = try a.print("{s}/work", .{root});
        if (task.given()) |files| try check.copyTree(a, io, try a.print("{s}/.", .{files}), dir);
        const home = parent.get("HOME") orelse return error.NoHome;
        try cwd.writeFile(io, .{
            .sub_path = try a.print("{s}/core/config/jig/init.lua", .{root}),
            .data = try settings(a, io, root, home, plan.providers),
        });
        const shell = try a.print("{s}/jig/shellenv", .{root});
        try cwd.writeFile(io, .{ .sub_path = shell, .data = try a.print("export TMPDIR={s}/tmp\n", .{root}) });

        const state = parent.get("XDG_STATE_HOME") orelse try a.print("{s}/.local/state", .{home});
        var env: Environ = .init(a);
        var it = parent.iterator();
        while (it.next()) |entry| {
            if (std.mem.startsWith(u8, entry.key_ptr.*, "XDG_")) continue;
            try env.put(entry.key_ptr.*, entry.value_ptr.*);
        }
        try env.put("XDG_STATE_HOME", state);
        try env.put("XDG_CONFIG_HOME", try a.print("{s}/core/config", .{root}));
        try env.put("XDG_DATA_HOME", try a.print("{s}/core/data", .{root}));
        try env.put("TMPDIR", try a.print("{s}/core/tmp", .{root}));
        try env.put("HOME", try a.print("{s}/home", .{root}));
        try env.put("BASH_ENV", shell);
        const tools = "/Library/Developer/CommandLineTools/usr/bin:/usr/bin:/bin";
        try env.put("PATH", try a.print("{s}/jig/bin:{s}", .{ root, tools }));
        return .{ .root = root, .dir = dir, .jig = jig, .state = try a.print("{s}/jig", .{state}), .env = env };
    }

    fn remove(self: *const Box, io: Io) void {
        Dir.cwd().deleteTree(io, self.root) catch |err| std.log.err("cleanup failed {t}", .{err});
    }

    /// Sends `prompt` to the agent, waits until it is done, and moves the session's files to `out`.
    fn work(
        self: *Box,
        a: Allocator,
        io: Io,
        plan: Plan,
        prompt: Str,
        out: Str,
        budget: f64,
        seen: *Spent,
    ) !void {
        defer self.stopCores(a, io);
        var core = try std.process.spawn(io, .{
            .argv = &.{ self.jig, "serve", "--stdio", "--model", plan.model },
            .cwd = .{ .path = self.dir },
            .environ_map = &self.env,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer core.kill(io);
        const stdin = core.stdin orelse return error.NoPipe;
        try stdin.writeStreamingAll(
            io,
            "{\"id\":1,\"method\":\"attach\",\"params\":{\"version\":1,\"name\":\"eval\"}}\n",
        );
        const id = try self.sessionId(a, io);
        const outcome = self.send(a, io, id, prompt, if (isFake(plan.model)) null else budget, seen);
        const stopped = try self.session(a, io, &.{ "stop", id });
        if (!stopped.term.success()) return error.StopFailed;
        const journal = try Session.findPath(a, io, try a.print("{s}/sessions", .{self.state}), id);
        const kept = Dir.path.dirname(journal) orelse return error.NoDirectory;
        const target = try a.print("{s}/session", .{out});
        const moved = try std.process.run(a, io, .{ .argv = &.{ "/bin/mv", kept, target } });
        if (!moved.term.success()) return error.MoveFailed;
        return outcome;
    }

    fn send(self: *Box, a: Allocator, io: Io, id: Str, prompt: Str, budget: ?f64, seen: *Spent) !void {
        const Done = union(enum) { sent: anyerror!std.process.RunResult, tick: Io.Cancelable!void };
        var buffer: [2]Done = undefined;
        var select: Io.Select(Done) = .init(io, &buffer);
        defer select.cancelDiscard();
        const limit = std.fmt.comptimePrint("{d}", .{time_limit});
        try select.concurrent(.sent, session, .{
            self, a, io, &[_]Str{ "send", id, prompt, "--wait", "--until", "quiescent", "--timeout", limit },
        });
        while (true) {
            try select.concurrent(.tick, Io.sleep, .{ io, Io.Duration.fromSeconds(2), .awake });
            switch (try select.await()) {
                .sent => |sent| return if ((try sent).term.success()) {} else error.AgentFailed,
                .tick => |tick| try tick,
            }
            const most = budget orelse continue;
            const status = try self.session(a, io, &.{ "rpc", id, "status", "{\"usage\":true}" });
            if (!status.term.success()) return error.StatusFailed;
            seen.* = try parseSpent(a, status.stdout);
            if (seen.stop(most)) |reason| return reason;
        }
    }

    fn sessionId(self: *const Box, a: Allocator, io: Io) !Str {
        for (0..150) |_| {
            const ids = try self.cores(a, io);
            if (ids.len > 0) return ids[0];
            try io.sleep(.fromMilliseconds(100), .awake);
        }
        return error.CoreDidNotStart;
    }

    fn cores(self: *const Box, a: Allocator, io: Io) ![]const Str {
        const listed = try self.session(a, io, &.{ "ls", "--json" });
        if (!listed.term.success()) return error.ListFailed;
        const Core = struct { id: Str };
        const found = try std.json.parseFromSliceLeaky([]Core, a, listed.stdout, .{ .ignore_unknown_fields = true });
        const ids = try a.alloc(Str, found.len);
        for (ids, found) |*id, core| id.* = core.id;
        return ids;
    }

    /// Stops the cores that the agent started and left running.
    fn stopCores(self: *Box, a: Allocator, io: Io) void {
        self.env.put("TMPDIR", a.print("{s}/tmp", .{self.root}) catch return) catch return;
        const ids = self.cores(a, io) catch return;
        for (ids) |id| _ = self.session(a, io, &.{ "stop", id }) catch return;
    }

    fn session(self: *const Box, a: Allocator, io: Io, args: []const Str) anyerror!std.process.RunResult {
        return std.process.run(a, io, .{
            .argv = try std.mem.concat(a, Str, &.{ &.{ self.jig, "session" }, args }),
            .cwd = .{ .path = self.dir },
            .environ_map = &self.env,
            .stdout_limit = .limited(4 << 20),
            .stderr_limit = .limited(1 << 20),
        });
    }
};

fn settings(a: Allocator, io: Io, root: Str, home: Str, providers: ?Str) !Str {
    const extra = if (providers) |path|
        try a.print("dofile({f})", .{std.json.fmt(try Dir.cwd().realPathFileAlloc(io, path, a), .{})})
    else
        "";
    return a.print(
        \\{s}
        \\jig.agents.default.tools = {{ "read", "write", "edit", "bash" }}
        \\jig.limits.depth = 0
        \\jig.sandbox = {{
        \\  write = {{ allow = {{ "{s}/work", "{s}/home", "{s}/tmp" }} }},
        \\  read = {{
        \\    allow = {{ "{s}", "{s}/.CFUserTextEncoding" }},
        \\    deny = {{ "/Users", "/Volumes", "/opt", "/private/tmp/*", "/private/var/folders", "{s}/core" }},
        \\  }},
        \\  env = {{ allow = {{ "BASH_ENV" }} }},
        \\  commands = {{ curl = "deny", wget = "deny", git = "deny" }},
        \\}}
        \\
    , .{ extra, root, root, root, root, home, root });
}
