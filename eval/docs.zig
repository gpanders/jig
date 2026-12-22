const std = @import("std");
const Io = std.Io;

const check = @import("docs/check.zig");
const Friction = @import("docs/Friction.zig");
const Review = @import("docs/Review.zig");
const trial = @import("docs/trial.zig");
const Session = @import("Session.zig");
const wilson95 = @import("stats.zig").wilson95;

pub const name = "docs";
pub const summary = "Measure how well agents build on jig from its documentation";

const usage =
    \\Usage: eval docs trial --budget=USD [--task=NAME] [--model=NAME] [--reviewer=NAME] [--trials=N]
    \\                       [--providers=FILE] JIG
    \\       eval docs review --budget=USD [--task=NAME] [--reviewer=NAME] [--providers=FILE] DIRECTORY JIG
    \\       eval docs report DIRECTORY
    \\
;

pub fn run(init: std.process.Init, args: []const []const u8) !void {
    const command = if (args.len > 0) args[0] else "";
    const arena = init.arena.allocator();
    var buffer: [4096]u8 = undefined;
    var output = Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &output.interface;
    if (std.mem.eql(u8, command, "report") and args.len == 2) {
        try report(arena, init.io, args[1], out);
        return out.flush();
    }
    const is_review = std.mem.eql(u8, command, "review");
    if ((is_review or std.mem.eql(u8, command, "trial")) and args.len > 1) {
        const dir = try if (is_review) trial.runReviews(init, args[1..], out) else trial.run(init, args[1..], out);
        try report(arena, init.io, dir, out);
        try out.print("{s}\n", .{dir});
        return out.flush();
    }
    try out.writeAll(usage);
    try out.flush();
    if (command.len > 0) return error.UnknownCommand;
}

/// How many reviewed trials had each problem.
const Problems = struct {
    reviews: u32 = 0,
    found: u32 = 0,
    one_reading: u32 = 0,
    first_version: u32 = 0,
    tested: u32 = 0,
    tests_passed: u32 = 0,
    wrong_guesses: u32 = 0,

    fn add(self: *Problems, review: Review) void {
        self.reviews += 1;
        inline for (.{ "found", "one_reading", "first_version", "tested", "tests_passed" }) |question| {
            if (!@field(review, question).yes) @field(self, question) += 1;
        }
        self.wrong_guesses += @intCast(review.wrong_guesses.len);
    }
};

/// The totals of the trials of one task.
const Totals = struct {
    problems: Problems = .{},
    friction: Friction = .{},
    trials: u32 = 0,
    /// Trials that the runner stopped, such as at the budget. `trials` leaves them out.
    stopped: u32 = 0,
    successes: u32 = 0,
    turns: u64 = 0,
    ms: u64 = 0,
    cost_usd: ?f64 = 0,

    fn add(self: *Totals, review: ?Review, friction: Friction, turns: usize, result: trial.Result) void {
        if (review) |found| self.problems.add(found);
        inline for (@typeInfo(Friction).@"struct".field_names) |field| {
            @field(self.friction, field) += @field(friction, field);
        }
        if (result.wasStopped()) self.stopped += 1 else self.trials += 1;
        if (result.success) self.successes += 1;
        self.turns += turns;
        self.ms += result.ms;
        self.cost_usd = if (self.cost_usd) |sum| if (result.cost_usd) |usd| sum + usd else null else null;
    }
};

test "task totals add friction and lose the cost when one trial has none" {
    var totals: Totals = .{};
    const result: trial.Result = .{ .task = .hook, .model = "m", .success = true, .ms = 5, .cost_usd = 0.5 };
    const yes: Review.Answer = .{ .yes = true, .why = "", .turns = &.{1} };
    const no: Review.Answer = .{ .yes = false, .why = "", .turns = &.{1} };
    totals.add(.{
        .found = yes,
        .one_reading = no,
        .first_version = yes,
        .tested = yes,
        .tests_passed = yes,
        .wrong_guesses = &.{.{ .guess = "", .actual = "", .turns = &.{1} }},
        .summary = "",
    }, .{ .searches = 2 }, 3, result);
    try std.testing.expectEqual(Problems{ .reviews = 1, .one_reading = 1, .wrong_guesses = 1 }, totals.problems);
    totals.add(null, .{ .searches = 1, .errors = 1 }, 4, .{ .task = .hook, .model = "m", .cost_usd = 0.25 });
    try std.testing.expectEqual(3, totals.friction.searches);
    try std.testing.expectEqual(1, totals.friction.errors);
    try std.testing.expectEqual(1, totals.successes);
    try std.testing.expectEqual(7, totals.turns);
    try std.testing.expectEqual(0.75, totals.cost_usd.?);
    totals.add(null, .{}, 1, .{ .task = .hook, .model = "m" });
    try std.testing.expectEqual(null, totals.cost_usd);
    totals.add(null, .{}, 1, .{ .task = .hook, .model = "m", .failure = "BudgetReached" });
    try std.testing.expectEqual(3, totals.trials);
    try std.testing.expectEqual(1, totals.stopped);
}

test "a report covers each trial and ignores sessions in the agent's files" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tool-1/work/state");
    try tmp.dir.writeFile(io, .{ .sub_path = "tool-1/work/state/1.jsonl", .data = "not a trial" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "tool-1/result.json",
        .data = "{\"task\":\"tool\",\"model\":\"m\",\"failure\":\"CoreDidNotStart\"}",
    });
    var out: Io.Writer.Allocating = .init(a);
    try report(a, io, try tmp.dir.realPathFileAlloc(io, ".", a), &out.writer);
    try std.testing.expectEqual(2, std.mem.countScalar(u8, out.written(), '\n'));
    try std.testing.expect(std.mem.find(u8, out.written(), "CoreDidNotStart") != null);
}

/// Prints one line for each trial in `path` and one for each task.
fn report(arena: std.mem.Allocator, io: Io, path: []const u8, out: *Io.Writer) !void {
    var totals: std.EnumArray(check.Task, Totals) = .initFill(.{});
    var trials: usize = 0;
    for (try trial.trialNames(arena, io, path)) |entry| {
        const full = try Io.Dir.path.join(arena, &.{ path, entry });
        const result = try trial.readJson(trial.Result, arena, io, full, trial.result_name) orelse continue;
        trials += 1;
        const session: ?Session = if (trial.findJournal(arena, io, full)) |journal|
            try Session.load(arena, io, journal)
        else |err| switch (err) {
            error.FileNotFound, error.NoJournal => null,
            else => return err,
        };
        const reviewed = try trial.readJson(trial.Reviewed, arena, io, full, trial.review_name);
        const friction: Friction = if (session) |*found| Friction.count(found) else .{};
        const turns = if (session) |found| found.turns.len else 0;
        try out.print("{f}\n", .{std.json.fmt(.{
            .trial = entry,
            .review = reviewed,
            .friction = friction,
            .turns = turns,
            .result = result,
        }, .{})});
        totals.getPtr(result.task).add(if (reviewed) |found| found.review else null, friction, turns, result);
    }
    if (trials == 0) return error.NoTrials;
    for (std.enums.values(check.Task)) |task| {
        const sum = totals.get(task);
        if (sum.trials + sum.stopped == 0) continue;
        try out.print("{f}\n", .{std.json.fmt(.{
            .task = task,
            .totals = sum,
            .wilson95 = wilson95(sum.successes, sum.trials),
        }, .{})});
    }
}

test {
    _ = Friction;
    _ = check;
    _ = Review;
    _ = trial;
}
