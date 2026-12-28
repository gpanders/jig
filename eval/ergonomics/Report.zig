const std = @import("std");

const Journal = @import("../../src/session/Journal.zig");
const Session = @import("../Session.zig");
const Episode = @import("Episode.zig");

const Report = @This();

test "overlapping episodes count one affected step and keep evidence local" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const secret = "CANARY-private";
    const call: Session.Call = .{ .name = secret, .id = secret, .text = secret, .step = 0, .failed = true };
    const session: Session = .{ .id = secret, .project = secret, .steps = &.{
        .{ .model = secret, .id = 0, .time = 1, .count = 1 },
        .{ .model = secret, .id = 1, .time = 2, .tokens = 0 },
    }, .calls = &.{call} };
    var report: Report = .{};
    try report.include(a, session, &.{
        .{ .kind = .timeout, .call = call, .magnitude = 1 },
        .{ .kind = .repeated_failure, .call = call, .magnitude = 2 },
    }, .{});
    try std.testing.expectEqual(2, report.steps);
    try std.testing.expectEqual(1, report.affected);
    try std.testing.expectEqual(1, report.usage_steps);
    const json = try std.json.Stringify.valueAlloc(a, report, .{});
    try std.testing.expect(std.mem.find(u8, json, secret) == null);
    try std.testing.expectEqualStrings(json, try std.json.Stringify.valueAlloc(a, report, .{}));
}

test "histogram JSON ends at the highest nonempty bucket" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var used: Histogram = .{};
    used.add(0);
    used.add(5);
    try std.testing.expectEqualStrings(
        \\{"counts":[1,0,0,1],"sum":5,"samples":2}
    , try std.json.Stringify.valueAlloc(a, used, .{}));
    const empty: Histogram = .{};
    try std.testing.expectEqualStrings(
        \\{"counts":[],"sum":0,"samples":0}
    , try std.json.Stringify.valueAlloc(a, empty, .{}));
}

test "a split counts each request on the side of its own time" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{"type":"session","version":1,"id":"x","cwd":"x","time":0}
        \\{"type":"usage","id":0,"parent":null,"time":1,"model":"m","input":1,"output":0,"cache_read":0,"cache_write":0}
        \\{"type":"assistant","id":1,"parent":0,"time":1,"model":"m","text":"a"}
        \\{"type":"usage","id":2,"parent":1,"time":3,"model":"m","input":4,"output":0,"cache_read":0,"cache_write":0}
        \\{"type":"assistant","id":3,"parent":2,"time":3,"model":"m","text":"b"}
        \\
    ;
    const session: Session = try .normalize(a, try Journal.read(a, text));
    var before: Report = .{};
    try before.include(a, session, &.{}, .{ .until = 2 });
    var after: Report = .{};
    try after.include(a, session, &.{}, .{ .from = 2 });
    try std.testing.expectEqual(1, before.requests);
    try std.testing.expectEqual(1, before.recorded_tokens);
    try std.testing.expectEqual(1, after.requests);
    try std.testing.expectEqual(4, after.recorded_tokens);
}
const Str = Session.Str;
const eql = std.mem.eql;
const Allocator = std.mem.Allocator;
const Kind = Episode.Kind;
const Histogram = struct {
    counts: [65]u64 = @splat(0),
    sum: u64 = 0,
    samples: u64 = 0,

    fn add(self: *Histogram, value: u64) void {
        self.samples += 1;
        self.sum +|= value;
        self.counts[64 - @as(u8, @clz(value))] += 1;
    }

    pub fn jsonStringify(self: Histogram, jw: anytype) !void {
        const used = if (std.mem.findLastNone(u64, &self.counts, &.{0})) |last| last + 1 else 0;
        try jw.write(.{ .counts = self.counts[0..used], .sum = self.sum, .samples = self.samples });
    }
};
const Metric = struct {
    version: u32 = 1,
    values: Histogram = .{},
    errors: u64 = 0,
};
const Metrics = std.enums.EnumFieldStruct(Kind, Metric, .{});

schema: u32 = 1,
sessions: u64 = 0,
partial: u64 = 0,
skipped: u64 = 0,
steps: u64 = 0,
affected: u64 = 0,
calls: u64 = 0,
results: u64 = 0,
parsed_calls: u64 = 0,
projections: u64 = 0,
errors: u64 = 0,
nested_calls: u64 = 0,
nested_results: u64 = 0,
nested_errors: u64 = 0,
usage_steps: u64 = 0,
step_tokens: Histogram = .{},
tool_ms: Histogram = .{},
watch_ms: Histogram = .{},
requests: u64 = 0,
recorded_tokens: u64 = 0,
jobs: u64 = 0,
completed_jobs: u64 = 0,
cost_usd: ?f64 = null,
priced_steps: u64 = 0,
metrics: Metrics = .{},
recovery: std.enums.EnumFieldStruct(Episode.Outcome, u64, 0) = .{},
retry_steps: Histogram = .{},
retry_calls: Histogram = .{},
retry_tokens: Histogram = .{},
retry_ms: Histogram = .{},
edit_batches: [7]u64 = @splat(0),
edit_errors: [7]u64 = @splat(0),

pub const Filter = struct {
    model: ?Str = null,
    provider: ?Str = null,
    revision: ?Str = null,
    project: ?Str = null,
    config: ?Str = null,
    role: ?Str = null,
    tool: ?Str = null,
    origin: ?Str = null,
    namespace: ?Str = null,
    from: i64 = std.math.minInt(i64),
    until: i64 = std.math.maxInt(i64),

    fn matches(expected: ?Str, actual: Str) bool {
        return if (expected) |name| eql(u8, name, actual) else true;
    }

    pub fn accepts(self: Filter, session: Session, step: Session.Step) bool {
        return self.acceptsAt(session, step.time, step.model);
    }

    pub fn acceptsCall(self: Filter, session: Session, call: Session.Call) bool {
        const step = session.steps[call.step];
        return self.acceptsAt(session, call.time orelse step.time, step.model);
    }

    fn acceptsAt(self: Filter, session: Session, time: i64, model: Str) bool {
        const slash = std.mem.findScalar(u8, model, '/') orelse 0;
        return time >= self.from and time < self.until and matches(self.model, model) and
            matches(self.provider, model[0..slash]) and matches(self.revision, session.revision) and
            matches(self.project, session.project) and matches(self.config, session.config) and
            matches(self.role, if (session.meta.parent == null) "root" else "child");
    }

    pub fn includes(self: Filter, call: Session.Call) bool {
        const end = std.mem.find(u8, call.name, "__") orelse 0;
        return matches(self.tool, call.name) and matches(self.namespace, call.name[0..end]) and
            matches(self.origin, if (call.parent == null) "model" else "script");
    }
};

pub fn include(self: *Report, arena: Allocator, session: Session, episodes: []const Episode, filter: Filter) !void {
    const included = try arena.alloc(bool, session.steps.len);
    const affected = try arena.alloc(bool, session.steps.len);
    @memset(affected, false);
    const restrict = filter.tool != null or filter.origin != null or filter.namespace != null;
    for (session.steps, included) |step, *keep| keep.* = !restrict and filter.accepts(session, step);
    var any_call = false;
    for (session.calls) |call| {
        if (!filter.includes(call) or !filter.acceptsCall(session, call)) continue;
        any_call = true;
        if (filter.accepts(session, session.steps[call.step])) included[call.step] = true;
        if (call.parent == null) {
            self.calls += 1;
            if (call.parsed) self.parsed_calls += 1;
            if (call.failed != null) self.results += 1;
            if (call.failed == true) self.errors += 1;
        } else {
            self.nested_calls += 1;
            if (call.failed != null) self.nested_results += 1;
            if (call.failed == true) self.nested_errors += 1;
        }
        if (call.facts.recorded) self.projections += 1;
        if (call.elapsed_ms) |ms| {
            if (std.mem.find(u8, call.name, "__watch_") != null) {
                self.watch_ms.add(ms);
            } else {
                self.tool_ms.add(ms);
            }
        }
        if (call.facts.job != null and !std.mem.startsWith(u8, call.name, "job__")) {
            self.jobs += 1;
            if (call.completion != null) self.completed_jobs += 1;
        }
        if (call.is("edit") and call.input.edits.len != 0) {
            const index = @min(call.input.edits.len, 7) - 1;
            if (call.failed != null) self.edit_batches[index] += 1;
            if (call.failed == true) self.edit_errors[index] += 1;
        }
    }
    if (!any_call and std.mem.findScalar(bool, included, true) == null) return;
    self.sessions += 1;
    if (session.partial) self.partial += 1;
    if (!restrict) for (session.usage) |usage| {
        if (!filter.acceptsAt(session, usage.time, usage.model)) continue;
        self.requests += 1;
        self.recorded_tokens += Journal.tokens(usage).total();
    };
    for (episodes) |item| {
        if (!filter.includes(item.call) or !filter.acceptsCall(session, item.call)) continue;
        if (included[item.call.step] and item.kind.affected()) affected[item.call.step] = true;
        self.observe(item);
    }
    for (session.steps, included, affected) |step, keep, hit| {
        if (!keep) continue;
        self.steps += 1;
        if (hit) self.affected += 1;
        if (step.cost_usd) |cost| {
            self.priced_steps += 1;
            self.cost_usd = (self.cost_usd orelse 0) + cost;
        }
        if (step.tokens) |tokens| {
            self.usage_steps += 1;
            self.step_tokens.add(tokens);
        }
    }
}

fn observe(self: *Report, item: Episode) void {
    switch (item.kind) {
        inline else => |kind| {
            const metric = &@field(self.metrics, @tagName(kind));
            metric.values.add(item.magnitude);
            if (item.call.failed == true) metric.errors += 1;
        },
    }
    if (item.kind != .recovery) return;
    switch (item.outcome) {
        inline else => |outcome| @field(self.recovery, @tagName(outcome)) += 1,
    }
    if (item.distance) |n| self.retry_steps.add(n);
    if (item.calls) |n| self.retry_calls.add(n);
    if (item.tokens) |n| self.retry_tokens.add(n);
    if (item.ms) |n| self.retry_ms.add(n);
}

pub fn print(self: *const Report, writer: *std.Io.Writer) !void {
    try writer.print("{d} sessions ({d} partial, {d} skipped)   {d}/{d} affected steps\n", .{
        self.sessions, self.partial, self.skipped, self.affected, self.steps,
    });
    try writer.print("model errors {d}/{d} of {d} calls   nested errors {d}/{d} of {d} calls\n", .{
        self.errors, self.results, self.calls, self.nested_errors, self.nested_results, self.nested_calls,
    });
    try writer.print("{d} tokens on {d}/{d} steps   {d} recorded tokens over {d} requests\n", .{
        self.step_tokens.sum, self.usage_steps, self.steps, self.recorded_tokens, self.requests,
    });
    try writer.print("tool time {d} ms on {d}/{d} calls", .{
        self.tool_ms.sum, self.tool_ms.samples, self.calls + self.nested_calls -| self.watch_ms.samples,
    });
    if (self.watch_ms.samples > 0) {
        try writer.print("   watch time {d} ms on {d} calls", .{ self.watch_ms.sum, self.watch_ms.samples });
    }
    try writer.writeByte('\n');
    if (self.cost_usd) |usd| try writer.print("USD {d:.6} on {d}/{d} steps\n", .{
        usd, self.priced_steps, self.steps,
    });
    inline for (comptime std.meta.tags(Kind)) |kind| {
        const metric = @field(self.metrics, @tagName(kind));
        if (metric.values.samples > 0) try writer.print("  {s} v{d}  {d}  sum {d}\n", .{
            @tagName(kind), metric.version, metric.values.samples, metric.values.sum,
        });
    }
    var any_edit = false;
    for (self.edit_batches) |count| any_edit = any_edit or count > 0;
    if (any_edit) {
        try writer.writeAll("edit batches");
        for (self.edit_batches, self.edit_errors, 1..) |count, errors, index| {
            if (count == 0) continue;
            if (index == 7) {
                try writer.print(" 7+ {d}/{d}", .{ errors, count });
            } else {
                try writer.print(" {d} {d}/{d}", .{ index, errors, count });
            }
        }
        try writer.writeByte('\n');
    }
    if (self.metrics.recovery.values.samples > 0) {
        try writer.print("recovery outcomes: unknown {d}  unresolved {d}  direct {d}  after_read {d}\n", .{
            self.recovery.unknown,
            self.recovery.unresolved,
            self.recovery.direct,
            self.recovery.after_read,
        });
        if (self.retry_steps.samples > 0) try writer.print("recovery distance {d}/{d}\n", .{
            self.retry_steps.sum, self.retry_steps.samples,
        });
        if (self.retry_calls.samples > 0) try writer.print("recovery calls {d}/{d}\n", .{
            self.retry_calls.sum, self.retry_calls.samples,
        });
        if (self.retry_tokens.samples > 0) try writer.print("recovery tokens {d}/{d}\n", .{
            self.retry_tokens.sum, self.retry_tokens.samples,
        });
        if (self.retry_ms.samples > 0) try writer.print("recovery ms {d}/{d}\n", .{
            self.retry_ms.sum, self.retry_ms.samples,
        });
    }
}

test "report retains zero prices and distinguishes unpriced requests" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var report: Report = .{};
    const session: Session = .{ .steps = &.{
        .{ .id = 0, .time = 0, .model = "m", .cost_usd = 0 },
        .{ .id = 1, .time = 1, .model = "m", .cost_usd = 0.125 },
        .{ .id = 2, .time = 2, .model = "m" },
    } };
    try report.include(a, session, &.{}, .{});
    try std.testing.expectEqual(2, report.priced_steps);
    try std.testing.expectEqual(0.125, report.cost_usd.?);
}

test "human report shows recorded tokens, recovery outcomes and edit batches" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const edit: Session.Call = .{
        .name = "edit",
        .step = 0,
        .id = "a",
        .failed = true,
        .input = .{ .edits = &.{ .null, .null } },
    };
    const usage: Journal.Usage = .{
        .id = 1,
        .parent = null,
        .time = 1,
        .model = "m",
        .input = 14,
        .output = 0,
        .cache_read = 0,
        .cache_write = 0,
    };
    const session: Session = .{
        .usage = &.{ usage, usage, usage },
        .steps = &.{.{ .id = 0, .time = 1, .model = "m" }},
        .calls = &.{edit},
    };
    var report: Report = .{};
    const episodes = [_]Episode{.{ .kind = .recovery, .call = edit, .magnitude = 1, .outcome = .after_read }};
    try report.include(a, session, &episodes, .{});
    var out: std.Io.Writer.Allocating = .init(a);
    try report.print(&out.writer);
    const text = out.written();
    try std.testing.expect(std.mem.find(u8, text, "42 recorded tokens over 3 requests") != null);
    try std.testing.expect(std.mem.find(u8, text, "edit batches 2 1/1") != null);
    try std.testing.expect(std.mem.find(u8, text, "after_read 1") != null);
    try std.testing.expect(std.mem.find(u8, text, " v1 ") != null);
}

test "report splits watch_ms from tool_ms and filters nested calls by call time" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const session: Session = .{
        .steps = &.{.{ .id = 0, .time = 100, .model = "m", .count = 1 }},
        .calls = &.{
            .{ .step = 0, .id = "p", .name = "lua", .time = 100, .failed = false, .elapsed_ms = 50 },
            .{
                .step = 0,
                .id = "p/1",
                .parent = "p",
                .name = "svc__watch_ev",
                .time = 500,
                .failed = false,
                .elapsed_ms = 600_000,
            },
        },
    };
    var report: Report = .{};
    try report.include(a, session, &.{}, .{ .from = 200 });
    try std.testing.expectEqual(1, report.sessions);
    try std.testing.expectEqual(0, report.calls);
    try std.testing.expectEqual(1, report.nested_calls);
    try std.testing.expectEqual(0, report.tool_ms.sum);
    try std.testing.expectEqual(600_000, report.watch_ms.sum);
}
