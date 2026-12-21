const std = @import("std");
const Session = @import("Session.zig");
const Report = @import("Report.zig");
const Io = std.Io;
const Str = Session.Str;

test "trial options reject spend, excess repetitions, missing options and empty comparisons" {
    const plan = try parse(&.{ "--trials=2", "a", "--case=smoke", "--model=fake", "--budget=0", "b" });
    try std.testing.expectEqualStrings("smoke", plan.case.name);
    try std.testing.expectEqual(2, plan.n);
    try std.testing.expectEqualStrings("a", plan.executables[0]);
    try std.testing.expectEqualStrings("b", plan.executables[1]);
    try std.testing.expectEqual(2, plan.conditions);
    const spend = parse(&.{ "--case=smoke", "--model=fake", "--trials=1", "--budget=5", "a" });
    try std.testing.expectError(error.SpendDisabled, spend);
    const many = parse(&.{ "--case=smoke", "--model=fake", "--trials=21", "--budget=0", "a" });
    try std.testing.expectError(error.BadTrials, many);
    try std.testing.expectError(error.MissingCase, parse(&.{ "--model=fake", "--trials=1", "--budget=0", "a" }));
    const none = parse(&.{ "--case=smoke", "--model=fake", "--trials=1", "--budget=0" });
    try std.testing.expectError(error.ExpectedExecutable, none);
    const three = parse(&.{ "--case=smoke", "--model=fake", "--trials=1", "--budget=0", "a", "b", "c" });
    try std.testing.expectError(error.TooManyExecutables, three);
    try std.testing.expectError(error.UnknownOption, parse(&.{"--seed=1"}));
}

test "trial verifiers reject incorrect answers and count failed time" {
    try std.testing.expect(!verify("wrong", "correct"));
    try std.testing.expect(verify("correct\n", "correct"));
    var stats: Stats = .{};
    stats.add(.{ .success = false, .ms = 10 });
    stats.add(.{ .success = true, .ms = 5 });
    try std.testing.expectEqual(15, stats.perSuccess().?.ms);
}

const Case = @import("Case.zig");
const files = @import("cases/files.zig");
const tools = @import("cases/tools.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Dir = Io.Dir;
const eql = std.mem.eql;
const Plan = struct { case: Case, model: Str, n: u32, executables: [2]Str, conditions: u8 };

fn parse(args: []const Str) !Plan {
    const Options = struct { case: ?Str = null, model: ?Str = null, trials: ?Str = null, budget: ?Str = null };
    var opts: Options = .{};
    var executables: [2]Str = @splat("");
    var conditions: u8 = 0;
    args: for (args) |arg| {
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (conditions == executables.len) return error.TooManyExecutables;
            executables[conditions] = arg;
            conditions += 1;
            continue;
        }
        const i = std.mem.findScalar(u8, arg, '=') orelse return error.ExpectedValue;
        inline for (@typeInfo(Options).@"struct".field_names) |field| {
            if (eql(u8, arg[2..i], field)) {
                @field(opts, field) = arg[i + 1 ..];
                continue :args;
            }
        }
        return error.UnknownOption;
    }
    const case_name = opts.case orelse return error.MissingCase;
    const model = opts.model orelse return error.MissingModel;
    const trials = opts.trials orelse return error.MissingTrials;
    const budget = opts.budget orelse return error.MissingBudget;
    if (conditions == 0) return error.ExpectedExecutable;
    if (!eql(u8, budget, "0")) return error.SpendDisabled;
    const n = try std.fmt.parseInt(u32, trials, 10);
    if (n == 0 or n > 20) return error.BadTrials;
    const fake = eql(u8, model, "fake");
    if (fake != eql(u8, case_name, "smoke")) return error.WrongProvider;
    if (!fake and builtin.os.tag != .macos) return error.RequiresCommandSandbox;
    if (model.len == 0) return error.BadModel;
    for (model) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "-._/:", ch) == null) return error.BadModel;
    }
    inline for (.{ files, tools }) |module| {
        for (module.cases) |case| {
            if (eql(u8, case.name, case_name)) return .{
                .case = case,
                .model = model,
                .n = n,
                .executables = executables,
                .conditions = conditions,
            };
        }
    }
    return error.UnknownCase;
}

fn verify(answer: Str, expected: Str) bool {
    return eql(u8, answer, expected) or (answer.len == expected.len + 1 and answer[expected.len] == '\n' and
        std.mem.startsWith(u8, answer, expected));
}

const Result = struct {
    success: bool,
    ms: u64,
    turns: u64 = 0,
    tokens: ?u64 = null,
    affected: u64 = 0,
    projections: u64 = 0,
    errors: u64 = 0,
    failure: ?Str = null,
};
const Stats = struct {
    n: u32 = 0,
    successes: u32 = 0,
    ms: u64 = 0,
    turns: u64 = 0,
    tokens: ?u64 = 0,
    const Average = struct { ms: f64, turns: f64, tokens: ?f64 };

    fn add(self: *Stats, result: Result) void {
        self.n += 1;
        if (result.success) self.successes += 1;
        self.ms += result.ms;
        self.turns += result.turns;
        self.tokens = if (result.tokens != null and self.tokens != null)
            (result.tokens orelse unreachable) + (self.tokens orelse unreachable)
        else
            null;
    }

    fn perSuccess(self: Stats) ?Average {
        if (self.successes == 0) return null;
        const n: f64 = @floatFromInt(self.successes);
        return .{
            .ms = @as(f64, @floatFromInt(self.ms)) / n,
            .turns = @as(f64, @floatFromInt(self.turns)) / n,
            .tokens = if (self.tokens) |v| @as(f64, @floatFromInt(v)) / n else null,
        };
    }

    fn interval(self: Stats) [2]f64 {
        const n: f64 = @floatFromInt(self.n);
        const p = @as(f64, @floatFromInt(self.successes)) / n;
        const z = 1.96;
        const center = (p + z * z / (2 * n)) / (1 + z * z / n);
        const radius = z * @sqrt((p * (1 - p) + z * z / (4 * n)) / n) / (1 + z * z / n);
        return .{ @max(0, center - radius), @min(1, center + radius) };
    }
};

pub fn run(io: Io, args: []const Str, writer: *Io.Writer, comptime detect: anytype) !void {
    const plan = try parse(args);
    var stats: [2]Stats = @splat(.{});
    for (0..plan.n) |round| {
        for (0..plan.conditions) |position| {
            const i = (round + position) % plan.conditions;
            var memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer memory.deinit();
            const started = Io.Clock.awake.now(io);
            var result = trial(memory.allocator(), io, plan, plan.executables[i], detect) catch |err|
                Result{ .success = false, .failure = @errorName(err), .ms = 0 };
            result.ms = @intCast(@divFloor(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));
            stats[i].add(result);
            try writer.print("{f}\n", .{std.json.fmt(.{ .condition = i, .trial = round, .result = result }, .{})});
            try writer.flush();
        }
    }
    for (stats[0..plan.conditions], 0..) |stat, i| {
        try writer.print("{f}\n", .{std.json.fmt(.{
            .condition = i,
            .case = plan.case.name,
            .runs = stat.n,
            .successes = stat.successes,
            .wilson95 = stat.interval(),
            .per_success = stat.perSuccess(),
        }, .{})});
    }
}

fn trial(a: Allocator, io: Io, plan: Plan, exe: Str, comptime detect: anytype) !Result {
    const dir = Dir.cwd();
    var random: [12]u8 = undefined;
    io.random(&random);
    const path = try a.print("/tmp/jig-eval-{x}", .{random});
    try dir.createDir(io, path, .fromMode(0o700));
    defer dir.deleteTree(io, path) catch |err| std.log.err("cleanup failed {t}", .{err});
    const root = try dir.realPathFileAlloc(io, path, a);
    const work = try a.print("{s}/work", .{root});
    const state = try a.print("{s}/state", .{root});
    try dir.createDirPath(io, try a.print("{s}/sub", .{work}));
    try dir.createDirPath(io, try a.print("{s}/config/jig", .{root}));
    const case = plan.case;
    try dir.writeFile(io, .{ .sub_path = try a.print("{s}/{s}", .{ work, case.path }), .data = case.fixture });
    for (case.extra_files) |extra| {
        try dir.writeFile(io, .{ .sub_path = try a.print("{s}/{s}", .{ work, extra.path }), .data = extra.data });
    }
    const init = try settings(a, io, plan);
    try dir.writeFile(io, .{ .sub_path = try a.print("{s}/config/jig/init.lua", .{root}), .data = init });
    var env: std.process.Environ.Map = .init(a);
    for ([_]Str{ "HOME", "TMPDIR", "XDG_RUNTIME_DIR" }) |name| try env.put(name, root);
    try env.put("XDG_CONFIG_HOME", try a.print("{s}/config", .{root}));
    try env.put("XDG_STATE_HOME", state);
    try env.put("PATH", "/usr/bin:/bin");
    const binary = try dir.realPathFileAlloc(io, exe, a);
    const model: Str = if (eql(u8, plan.model, "fake")) "fake" else "local_eval/trial";
    var child = try std.process.spawn(io, .{
        .argv = &.{ binary, "serve", "--stdio", "--model", model, "--thinking", "off" },
        .cwd = .{ .path = work },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var failure: ?anyerror = null;
    drive(a, io, &child, case) catch |err| {
        failure = err;
        child.kill(io);
    };
    if (failure == null and !(try child.wait(io)).success()) failure = error.ChildFailed;
    const sessions = journals(a, io, state) catch |err| return failure orelse err;
    var report: Report = .{};
    for (sessions) |session| {
        try report.include(a, session, try detect(a, session), .{});
    }
    const answer = try a.print("{s}/{s}", .{ work, case.answer });
    const text = dir.readFileAlloc(io, answer, a, .limited(4096)) catch "";
    const success = failure == null and verify(text, case.expected) and case.matches(sessions) and
        report.turns > 0 and report.turns <= case.turns;
    return .{
        .success = success,
        .turns = report.turns,
        .affected = report.affected,
        .projections = report.projections,
        .errors = report.errors,
        .ms = 0,
        .tokens = if (report.requests > 0) report.recorded_tokens else null,
        .failure = if (failure) |err| @errorName(err) else if (success) null else "verification",
    };
}

fn settings(a: Allocator, io: Io, plan: Plan) !Str {
    const runner = try std.process.executablePathAlloc(io, a);
    const provider = if (eql(u8, plan.model, "fake")) "" else try a.print(
        \\jig.providers.local_eval = {{
        \\  url="http://127.0.0.1:8080/v1/chat/completions",
        \\  models={{trial={{id="{s}",context_window=32768,max_output=2048}}}}
        \\}}
    , .{plan.model});
    return a.print(
        \\local runner = {f}
        \\jig.models.catalog = nil
        \\jig.providers = {{}}
        \\{s}
        \\jig.limits.depth = 0
        \\jig.sandbox = {{
        \\  network="none", write={{allow={{"."}}}},
        \\  read={{deny={{"/"}},allow={{".","/usr","/bin","/System","/dev/null","/private/etc"}}}}
        \\}}
        \\jig.agents.default.tools = {{ {s} }}
        \\{s}
        \\
    , .{ std.json.fmt(runner, .{}), provider, plan.case.tools, plan.case.settings });
}

fn journals(a: Allocator, io: Io, state: Str) ![]const Session {
    var dir = try Dir.cwd().openDir(io, state, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var list: std.ArrayList(Session) = .empty;
    var has_root = false;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!Session.isJournal(entry.path)) continue;
        const session = try Session.load(a, io, try Dir.path.join(a, &.{ state, entry.path }));
        if (session.meta.parent == null) has_root = true;
        try list.append(a, session);
    }
    if (!has_root) return error.NoJournal;
    return list.items;
}

fn drive(a: Allocator, io: Io, child: *std.process.Child, case: Case) !void {
    const Done = union(enum) { result: anyerror!void, timeout: Io.Cancelable!void };
    var buffer: [2]Done = undefined;
    var select: Io.Select(Done) = .init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.timeout, Io.sleep, .{ io, Io.Duration.fromSeconds(case.seconds), .awake });
    try select.concurrent(.result, exchange, .{ a, io, child, case });
    switch (try select.await()) {
        .result => |result| try result,
        .timeout => return error.Timeout,
    }
}

fn limitReached(limit: u32, replies: u32) bool {
    return replies > limit;
}

fn exchange(a: Allocator, io: Io, child: *std.process.Child, case: Case) !void {
    var reader = (child.stdout orelse return error.NoPipe).reader(io, try a.alloc(u8, 4 << 20));
    var buf: [2048]u8 = undefined;
    var writer = (child.stdin orelse return error.NoPipe).writer(io, &buf);
    const w = &writer.interface;
    try w.writeAll("{\"id\":1,\"method\":\"attach\",\"params\":{\"version\":1,\"name\":\"eval\"}}\n");
    try w.flush();
    const Attach = struct { result: struct { snapshot: struct { session: struct { id: Str } } } };
    const attached = try std.json.parseFromSliceLeaky(Attach, a, try reader.interface.takeDelimiterInclusive('\n'), .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    const id = attached.result.snapshot.session.id;
    try w.print("{f}\n", .{std.json.fmt(.{ .id = 2, .method = "subscribe", .params = .{ .agent = id } }, .{})});
    try w.print("{f}\n", .{std.json.fmt(.{
        .id = 3,
        .method = "prompt_send",
        .params = .{ .agent = id, .text = case.task },
    }, .{})});
    try w.flush();
    var replies: u32 = 0;
    var accepted = false;
    var completed = false;
    for (0..100000) |_| {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.startsWith(u8, line, "{\"id\":3,")) {
            if (std.mem.find(u8, line, "\"result\":") == null) return error.Rejected;
            accepted = true;
        }
        if (std.mem.startsWith(u8, line, "{\"method\":\"reply\"")) {
            replies += 1;
            if (limitReached(case.turns, replies)) break;
        }
        if (!accepted or !std.mem.startsWith(u8, line, "{\"method\":\"agent_updated\"")) continue;
        if (std.mem.find(u8, line, "\"ended\":{") != null) {
            completed = std.mem.find(u8, line, "\"reason\":\"completed\"") != null;
            break;
        }
    }
    try w.writeAll("{\"id\":4,\"method\":\"stop\"}\n");
    try w.flush();
    while (true) {
        _ = reader.interface.discardDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
    }
    if (!completed and !limitReached(case.turns, replies)) return error.Incomplete;
}

test "correct answer alone cannot satisfy a tool task" {
    const job = tools.cases[3];
    try std.testing.expect(!job.matches(&.{.{}}));
    try std.testing.expect(job.matches(&.{.{ .calls = &.{
        .{ .turn = 0, .name = "bash", .id = "a", .failed = false, .input = .{ .background = true }, .completion = 5 },
    } }}));
    const cwd = tools.cases[2];
    try std.testing.expect(!cwd.matches(&.{.{ .calls = &.{
        .{ .turn = 0, .name = "bash", .id = "a", .failed = false, .input = .{ .command = "cd sub && cat data" } },
    } }}));
    try std.testing.expect(cwd.matches(&.{.{ .calls = &.{
        .{ .turn = 0, .name = "bash", .id = "a", .failed = false, .input = .{ .command = "cat data", .cwd = "sub" } },
    } }}));
    const nested = tools.cases[5];
    const root_spawn: Session = .{ .calls = &.{
        .{ .turn = 0, .name = "agent__spawn", .id = "a", .failed = false },
    } };
    const child_msg: Session = .{
        .meta = .{ .parent = "root" },
        .calls = &.{.{ .turn = 0, .name = "agent__message", .id = "b", .failed = false }},
    };
    try std.testing.expect(!nested.matches(&.{root_spawn}));
    try std.testing.expect(nested.matches(&.{ root_spawn, child_msg }));
}

test "the trial budget stops after the last allowed reply" {
    try std.testing.expect(!limitReached(2, 1));
    try std.testing.expect(!limitReached(2, 2));
    try std.testing.expect(limitReached(2, 3));
}
