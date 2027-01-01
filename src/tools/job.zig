//! Background tools and their results.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const owned = @import("../base/owned.zig");
const content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const results = @import("../protocol/result.zig");
const Spilled = @import("OutputFile.zig").Spilled;
const registry_mod = @import("registry.zig");
const schema = @import("schema.zig");
const staged = @import("staged.zig");
const tools = @import("tools.zig");

const namespace_description = "Manage background jobs started by this agent.";

const JobId = schema.Integer(.{
    .description = "The number of the job.",
    .min = 1,
    .max = std.math.maxInt(u32),
});

const Lifecycle = enum { running, completed, failed, stopped };

fn lifecycle(status: ?Jobs.Status) Lifecycle {
    return if (status) |ended| switch (ended) {
        .completed => .completed,
        .failed => .failed,
        .stopped => .stopped,
    } else .running;
}

const JobData = struct {
    job: ?u32 = null,
    tool: ?[]const u8 = null,
    label: ?[]const u8 = null,
    status: ?Lifecycle = null,
    elapsed: ?f64 = null,
    progress: ?[]const u8 = null,
    active_ago: ?f64 = null,
    result: ?std.json.Value = null,
    @"error": ?[]const u8 = null,
    output: ?[]const u8 = null,
    omitted: ?u64 = null,
    denied: ?[]const []const u8 = null,
    file: ?[]const u8 = null,
    file_bytes: ?u64 = null,
    file_total: ?u64 = null,
    body: ?tools.content.Body = null,
};

pub const JobOutput = struct {
    ended: ?staged.Ended = null,
    text: []const u8,
    job: ?u32 = null,
    tool: ?[]const u8 = null,
    label: ?[]const u8 = null,
    status: ?Lifecycle = null,
    elapsed: ?f64 = null,
    progress: ?[]const u8 = null,
    active_ago: ?f64 = null,
    details_json: []const u8 = "",
    failure: ?[]const u8 = null,
    output: ?[]const u8 = null,
    omitted: u64 = 0,
    denied: []const []const u8 = &.{},
    file: ?[]const u8 = null,
    file_bytes: u64 = 0,
    file_total: u64 = 0,
    body: tools.content.Body = &.{},
};

fn jobData(arena: Allocator, output: JobOutput) Allocator.Error!JobData {
    const result: ?std.json.Value = if (output.status != .completed)
        null
    else if (output.details_json.len == 0)
        null
    else
        std.json.parseFromSliceLeaky(std.json.Value, arena, output.details_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .{ .string = output.details_json },
        };
    return .{
        .job = output.job,
        .tool = output.tool,
        .label = output.label,
        .status = output.status,
        .elapsed = output.elapsed,
        .progress = output.progress,
        .active_ago = output.active_ago,
        .result = result,
        .@"error" = output.failure,
        .output = if (output.job == null) output.text else output.output,
        .omitted = if (output.omitted > 0) output.omitted else null,
        .denied = if (output.denied.len > 0) output.denied else null,
        .file = output.file,
        .file_bytes = if (output.file != null) output.file_bytes else null,
        .file_total = if (output.file_total > output.file_bytes) output.file_total else null,
        .body = if (output.body.len > 0) output.body else null,
    };
}

const quiet_warning_seconds: f64 = 30.0;
const max_duration_seconds: f64 = 9999.0 * 3600.0;
const no_jobs_text = "no background jobs";

fn statusRole(status: Lifecycle, active_ago: ?f64) tools.content.Role {
    return switch (status) {
        .running => if (active_ago) |ago| (if (ago >= quiet_warning_seconds) .warning else .added) else .added,
        .completed, .stopped => .muted,
        .failed => .err,
    };
}

fn formatDuration(buf: []u8, raw_seconds: f64) []const u8 {
    const clamped = if (!std.math.isFinite(raw_seconds) or raw_seconds < 0)
        0.0
    else
        @min(raw_seconds, max_duration_seconds);
    if (clamped < 60.0) {
        return std.mem.print(buf, "{d:.1}s", .{clamped}) catch "";
    }
    const whole: u64 = @intFromFloat(@round(clamped));
    if (whole < 3600) {
        return std.mem.print(buf, "{d}m {d:0>2}s", .{ whole / 60, whole % 60 }) catch "";
    }
    return std.mem.print(buf, "{d}h {d:0>2}m", .{ whole / 3600, (whole % 3600) / 60 }) catch "";
}

fn appendEscapedMarkdownCell(out: *std.ArrayList(u8), arena: Allocator, raw: []const u8) Allocator.Error!void {
    for (raw) |c| {
        switch (c) {
            '\r', '\n' => try out.append(arena, ' '),
            '\\', '`', '*', '_', '[', ']', '<', '>', '|' => {
                try out.append(arena, '\\');
                try out.append(arena, c);
            },
            else => try out.append(arena, c),
        }
    }
}

fn appendMarkdownTableHeader(md: *std.ArrayList(u8), arena: Allocator, cols: []const []const u8) Allocator.Error!void {
    try md.append(arena, '|');
    for (cols) |col| try md.print(arena, " {s} |", .{col});
    try md.appendSlice(arena, "\n|");
    for (cols) |_| try md.appendSlice(arena, " --- |");
}

fn distinctLabel(label: []const u8, raw_tool: []const u8, dotted_tool: []const u8) ?[]const u8 {
    if (label.len == 0) return null;
    if (std.mem.eql(u8, label, raw_tool) or std.mem.eql(u8, label, dotted_tool)) return null;
    return label;
}

fn renderSingleSummary(arena: Allocator, data: JobData) Allocator.Error!tools.content.Content {
    const status = data.status orelse .running;
    const label_role = statusRole(status, data.active_ago);
    const tail_role: tools.content.Role = if (status == .failed) .err else .muted;
    var dur_buf: [32]u8 = undefined;
    var ago_buf: [32]u8 = undefined;
    var tail: std.ArrayList(u8) = .empty;
    if (data.elapsed) |elapsed| {
        try tail.print(arena, " \u{00b7} {s}", .{formatDuration(&dur_buf, elapsed)});
    }
    if (status == .running) {
        if (data.active_ago) |ago| {
            try tail.print(arena, " (active {s} ago)", .{formatDuration(&ago_buf, ago)});
        }
        if (data.progress) |progress| {
            if (progress.len > 0) {
                try tail.print(arena, " \u{00b7} {f}", .{std.unicode.fmtUtf8(progress)});
            }
        }
    }
    if (tail.items.len == 0) {
        return tools.content.role(arena, @tagName(status), label_role);
    }
    return arena.dupe(tools.content.Span, &.{
        .{ .text = @tagName(status), .style = .{ .role = label_role } },
        .{ .text = tail.items, .style = .{ .role = tail_role } },
    });
}

fn renderStatusBody(arena: Allocator, text: []const u8, data: JobData) Allocator.Error!tools.content.Body {
    const id = data.job orelse return tools.content.plainBody(arena, text);
    const status = data.status orelse .running;
    const progress: ?[]const u8 = if (status == .running) blk: {
        if (data.progress) |p| if (p.len > 0) break :blk p;
        break :blk null;
    } else null;
    const active_ago: ?f64 = if (status == .running) data.active_ago else null;
    var md: std.ArrayList(u8) = .empty;

    const tool_name = data.tool orelse "";
    const label = distinctLabel(data.label orelse "", tool_name, tool_name);
    try md.appendSlice(arena, "**");
    if (label) |shown_label| {
        try appendEscapedMarkdownCell(&md, arena, shown_label);
    } else {
        try md.print(arena, "Job {d}", .{id});
    }
    try md.appendSlice(arena, "**");
    if (tool_name.len > 0) try md.print(arena, " `{s}`", .{tool_name});
    try md.appendSlice(arena, "\n\n");

    var cols_buf: [4][]const u8 = undefined;
    var col_count: usize = 0;
    cols_buf[col_count] = "Status";
    col_count += 1;
    if (data.elapsed != null) {
        cols_buf[col_count] = "Elapsed";
        col_count += 1;
    }
    if (active_ago != null) {
        cols_buf[col_count] = "Last active";
        col_count += 1;
    }
    if (progress != null) {
        cols_buf[col_count] = "Activity";
        col_count += 1;
    }
    try appendMarkdownTableHeader(&md, arena, cols_buf[0..col_count]);

    var dur_buf: [32]u8 = undefined;
    var ago_buf: [32]u8 = undefined;
    try md.print(arena, "\n| {s} |", .{@tagName(status)});
    if (data.elapsed) |elapsed| try md.print(arena, " {s} |", .{formatDuration(&dur_buf, elapsed)});
    if (active_ago) |ago| try md.print(arena, " {s} ago |", .{formatDuration(&ago_buf, ago)});
    if (progress) |p| {
        try md.appendSlice(arena, " ");
        try appendEscapedMarkdownCell(&md, arena, p);
        try md.appendSlice(arena, " |");
    }
    return tools.content.markdownBody(arena, md.items);
}

fn renderReport(arena: Allocator, text: []const u8, data: JobData) Allocator.Error!tools.RenderedResult {
    const rendered = data.body orelse try tools.CallOutput.render(arena, data);
    const body = if (rendered.len > 0) rendered else try renderStatusBody(arena, text, data);
    return .{
        .summary = try renderSingleSummary(arena, data),
        .body = body,
    };
}

fn renderListSummaryFromText(arena: Allocator, listed: []const u8) Allocator.Error!tools.content.Content {
    if (std.mem.eql(u8, listed, no_jobs_text)) return tools.content.role(arena, "no jobs", .muted);
    var running: usize = 0;
    var completed: usize = 0;
    var failed: usize = 0;
    var stopped: usize = 0;
    var lines = std.mem.splitScalar(u8, listed, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "): running (") != null) {
            running += 1;
        } else if (std.mem.find(u8, line, " completed after ") != null) {
            completed += 1;
        } else if (std.mem.find(u8, line, " failed after ") != null) {
            failed += 1;
        } else if (std.mem.find(u8, line, " was stopped after ") != null) {
            stopped += 1;
        }
    }
    var spans: std.ArrayList(tools.content.Span) = .empty;
    const parts = [_]struct { count: usize, label: []const u8, role: tools.content.Role }{
        .{ .count = running, .label = "running", .role = .added },
        .{ .count = completed, .label = "completed", .role = .muted },
        .{ .count = failed, .label = "failed", .role = .err },
        .{ .count = stopped, .label = "stopped", .role = .muted },
    };
    for (parts) |part| {
        if (part.count == 0) continue;
        if (spans.items.len > 0) {
            try spans.append(arena, .{ .text = " \u{00b7} ", .style = .{ .role = .muted } });
        }
        try spans.append(arena, .{
            .text = try arena.print("{d} {s}", .{ part.count, part.label }),
            .style = .{ .role = part.role },
        });
    }
    if (spans.items.len == 0) {
        const count = 1 + std.mem.countScalar(u8, listed, '\n');
        const label = try arena.print("{d} {s}", .{ count, if (count == 1) "job" else "jobs" });
        return tools.content.role(arena, label, .muted);
    }
    return spans.items;
}

fn renderListBody(
    arena: Allocator,
    listed: []const Jobs.Summary,
    dotted_tools: []const []const u8,
) Allocator.Error!tools.content.Body {
    if (listed.len == 0) return tools.content.markdownBody(arena, "No background jobs.");
    var any_active = false;
    for (listed) |info| {
        if (info.since_activity_ms != null) {
            any_active = true;
            break;
        }
    }
    var md: std.ArrayList(u8) = .empty;
    const with_active = [_][]const u8{ "Job", "Tool", "Status", "Elapsed", "Active", "Detail" };
    const without_active = [_][]const u8{ "Job", "Tool", "Status", "Elapsed", "Detail" };
    try appendMarkdownTableHeader(&md, arena, if (any_active) &with_active else &without_active);
    var dur_buf: [32]u8 = undefined;
    var ago_buf: [32]u8 = undefined;
    for (listed, dotted_tools) |info, tool_name| {
        const status = lifecycle(info.status);
        try md.print(arena, "\n| **#{d}** | `{s}` | {s} | {s} |", .{
            info.id,
            tool_name,
            @tagName(status),
            formatDuration(&dur_buf, secondsOf(info.elapsed_ms)),
        });
        if (any_active) {
            if (info.since_activity_ms) |ms| {
                try md.print(arena, " {s} ago |", .{formatDuration(&ago_buf, secondsOf(ms))});
            } else {
                try md.appendSlice(arena, " \u{2014} |");
            }
        }
        const detail = if (info.progress.len > 0)
            info.progress
        else
            distinctLabel(info.label, info.tool, tool_name) orelse "";
        try md.appendSlice(arena, " ");
        if (detail.len > 0) {
            try appendEscapedMarkdownCell(&md, arena, detail);
        } else {
            try md.appendSlice(arena, "\u{2014}");
        }
        try md.appendSlice(arena, " |");
    }
    return tools.content.markdownBody(arena, md.items);
}

fn invalid(detail: tools.Detail, message: []const u8) error{InvalidArguments} {
    detail.set(message);
    return error.InvalidArguments;
}

fn statusLine(buffer: []u8, id: u32, status: Jobs.Status, seconds: f64) []const u8 {
    const verb = if (status == .stopped) "was stopped" else @tagName(status);
    return std.mem.print(buffer, "job {d} {s} after {d:.2}s", .{ id, verb, seconds }) catch "";
}

pub const status_tool = struct {
    pub const definition = .{
        .name = "job__status",
        .icon = "clock",
        .description = "Show the status of one or all background jobs.",
        .background = false,
        .namespace_description = namespace_description,
        .Args = Args,
        .execute = execute,
    };

    pub const Args = struct {
        id: ?schema.Integer(.{
            .description = "The number of the job. Omit it to list every job.",
            .min = 1,
            .max = std.math.maxInt(u32),
        }) = null,
    };

    pub const Data = JobData;
    pub const resultData = jobData;

    pub fn renderResult(arena: Allocator, text: []const u8, data: Data) Allocator.Error!tools.RenderedResult {
        if (data.job != null) return renderReport(arena, text, data);
        const listed = data.output orelse text;
        return .{
            .summary = try renderListSummaryFromText(arena, listed),
            .body = data.body orelse try tools.content.plainBody(arena, listed),
        };
    }

    pub fn execute(
        env: tools.Env,
        rt: tools.Runtime,
        detail: tools.Detail,
        arena: Allocator,
        args: Args,
    ) !JobOutput {
        const lease = try acquireJobs(rt, detail);
        defer lease.release();
        const agent_id = env.metadata.agent_id orelse "";
        const given = args.id orelse return formatList(arena, try lease.jobs.list(arena, agent_id));
        const id: u32 = @intCast(given.value);
        const info = try lease.jobs.statusOf(arena, agent_id, id) orelse return missing(detail, arena, id);
        return formatStatus(arena, info);
    }

    pub fn renderCall(arena: Allocator, _: tools.RenderContext, args: Args) Allocator.Error!tools.RenderedCall {
        const given = args.id orelse return .{ .summary = try tools.content.text(arena, "all jobs") };
        return summarize(arena, given.value);
    }
};

pub const output_tool = struct {
    pub const definition = .{
        .name = "job__output",
        .icon = "clock",
        .description = "Read a job's new output since the last read, and its result once it ended.",
        .background = false,
        .namespace_description = namespace_description,
        .Args = Args,
        .execute = execute,
    };

    pub const Args = struct {
        id: JobId,
    };

    pub const Data = JobData;
    pub const resultData = jobData;
    pub const renderResult = renderReport;

    pub fn execute(
        env: tools.Env,
        rt: tools.Runtime,
        detail: tools.Detail,
        arena: Allocator,
        args: Args,
    ) !JobOutput {
        const lease = try acquireJobs(rt, detail);
        defer lease.release();
        const id: u32 = @intCast(args.id.value);
        const owner = env.metadata.agent_id orelse "";
        const report = try lease.jobs.read(arena, owner, id) orelse return missing(detail, arena, id);
        return formatReport(arena, id, report, null);
    }

    pub fn renderCall(arena: Allocator, _: tools.RenderContext, args: Args) Allocator.Error!tools.RenderedCall {
        return summarize(arena, args.id.value);
    }
};

pub const wait_tool = struct {
    pub const definition = .{
        .name = "job__wait",
        .icon = "clock",
        .description = "Wait for a job. Return its final staged result on success, or a job report.",
        .background = false,
        .visibility = tools.Visibility.lua,
        .namespace_description = namespace_description,
        .Args = Args,
        .execute = execute,
    };

    pub const Args = struct {
        id: JobId,
        timeout: ?schema.Integer(.{
            .description = "The most seconds to wait (default 30, max 300).",
            .min = 1,
            .max = 300,
        }) = null,
    };

    const default_seconds: i64 = 30;

    pub const Data = JobData;
    pub const resultData = jobData;
    pub const renderResult = renderReport;

    pub fn execute(
        env: tools.Env,
        call: tools.Call,
        rt: tools.Runtime,
        detail: tools.Detail,
        arena: Allocator,
        args: Args,
    ) !JobOutput {
        const lease = try acquireJobs(rt, detail);
        defer lease.release();
        const id: u32 = @intCast(args.id.value);
        const seconds = if (args.timeout) |given| given.value else default_seconds;
        const timeout_ms: u64 = @intCast(seconds * std.time.ms_per_s);
        const agent_id = env.metadata.agent_id orelse "";
        const outcome = try lease.jobs.wait(arena, agent_id, id, timeout_ms, call.abort, call.restart) orelse
            return missing(detail, arena, id);
        const note: ?[]const u8 = if (outcome.aborted)
            try formatRunningLine(
                arena,
                try arena.print("wait interrupted; job {d} is still running", .{id}),
                outcome.report.elapsed_ms,
                outcome.report.since_activity_ms,
                outcome.report.progress,
            )
        else if (outcome.timed_out)
            try formatRunningLine(
                arena,
                try arena.print("job {d} is still running after waiting {d}s", .{ id, seconds }),
                outcome.report.elapsed_ms,
                outcome.report.since_activity_ms,
                outcome.report.progress,
            )
        else
            null;
        if (outcome.report.status == .completed) {
            if (outcome.report.completed) |completed| return .{ .text = "", .ended = .{ .completed = completed } };
        }
        return formatReport(arena, id, outcome.report, note);
    }

    pub fn renderCall(arena: Allocator, _: tools.RenderContext, args: Args) Allocator.Error!tools.RenderedCall {
        return summarize(arena, args.id.value);
    }
};

pub const stop_tool = struct {
    pub const definition = .{
        .name = "job__stop",
        .icon = "clock",
        .description = "Stop a running job.",
        .background = false,
        .namespace_description = namespace_description,
        .Args = Args,
        .execute = execute,
    };

    pub const Args = struct {
        id: JobId,
    };

    pub const Data = JobData;
    pub const resultData = jobData;
    pub const renderResult = renderReport;

    pub fn execute(
        env: tools.Env,
        rt: tools.Runtime,
        detail: tools.Detail,
        arena: Allocator,
        args: Args,
    ) !JobOutput {
        const lease = try acquireJobs(rt, detail);
        defer lease.release();
        const id: u32 = @intCast(args.id.value);
        return switch (lease.jobs.stop(env.metadata.agent_id orelse "", id)) {
            .stopped => .{
                .text = try arena.print("stopped job {d}", .{id}),
                .job = id,
                .status = .stopped,
            },
            .not_found => missing(detail, arena, id),
            .not_running => invalid(detail, try arena.print("job {d} is not running", .{id})),
        };
    }

    pub fn renderCall(arena: Allocator, _: tools.RenderContext, args: Args) Allocator.Error!tools.RenderedCall {
        return summarize(arena, args.id.value);
    }
};

fn acquireJobs(rt: tools.Runtime, detail: tools.Detail) !tools.Runtime.JobsLease {
    return rt.acquireJobs() orelse return invalid(detail, "background jobs are not available here");
}

fn missing(detail: tools.Detail, arena: Allocator, id: u32) !JobOutput {
    return invalid(detail, try arena.print("there is no job {d}", .{id}));
}

fn summarize(arena: Allocator, id: i64) Allocator.Error!tools.RenderedCall {
    return .{ .summary = try tools.content.text(arena, try arena.print("job {d}", .{id})) };
}

fn secondsOf(ms: u64) f64 {
    return @as(f64, @floatFromInt(ms)) / std.time.ms_per_s;
}

fn optionalSeconds(ms: ?u64) ?f64 {
    return if (ms) |value| secondsOf(value) else null;
}

fn formatRunningLine(
    arena: Allocator,
    prefix: []const u8,
    elapsed_ms: u64,
    since_activity_ms: ?u64,
    progress: []const u8,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "[{s}, elapsed {d:.2}s", .{ prefix, secondsOf(elapsed_ms) });
    if (since_activity_ms) |ms| {
        try out.print(arena, ", active {d:.2}s ago", .{secondsOf(ms)});
    }
    if (progress.len > 0) {
        try out.print(arena, ": {f}", .{std.unicode.fmtUtf8(progress)});
    }
    try out.append(arena, ']');
    return out.items;
}

fn formatStatus(arena: Allocator, info: Jobs.Summary) !JobOutput {
    const tool_name = try protocol.dottedToolName(arena, info.tool);
    const elapsed = secondsOf(info.elapsed_ms);
    var line_buffer: [256]u8 = undefined;
    const text = if (info.status) |ended|
        try arena.print("[{s}]", .{statusLine(&line_buffer, info.id, ended, elapsed)})
    else
        try formatRunningLine(
            arena,
            try arena.print("job {d} ({s}) is running", .{ info.id, tool_name }),
            info.elapsed_ms,
            info.since_activity_ms,
            info.progress,
        );
    return .{
        .text = text,
        .job = info.id,
        .tool = tool_name,
        .label = distinctLabel(info.label, info.tool, tool_name),
        .status = lifecycle(info.status),
        .elapsed = elapsed,
        .progress = if (info.progress.len > 0) info.progress else null,
        .active_ago = optionalSeconds(info.since_activity_ms),
    };
}

fn formatList(arena: Allocator, listed: []const Jobs.Summary) !JobOutput {
    if (listed.len == 0) {
        return .{ .text = no_jobs_text, .body = try renderListBody(arena, listed, &.{}) };
    }
    const dotted_tools = try arena.alloc([]const u8, listed.len);
    for (listed, dotted_tools) |info, *slot| {
        slot.* = try protocol.dottedToolName(arena, info.tool);
    }
    const body = try renderListBody(arena, listed, dotted_tools);
    var out: std.ArrayList(u8) = .empty;
    for (listed, dotted_tools, 0..) |info, tool_name, index| {
        if (index > 0) try out.append(arena, '\n');
        const seconds = secondsOf(info.elapsed_ms);
        if (info.status) |ended| {
            var line_buffer: [256]u8 = undefined;
            try out.print(
                arena,
                "{s} ({s})",
                .{ statusLine(&line_buffer, info.id, ended, seconds), tool_name },
            );
        } else {
            try out.print(arena, "job {d} ({s}): running ({d:.2}s", .{ info.id, tool_name, seconds });
            if (info.since_activity_ms) |ms| {
                try out.print(arena, ", active {d:.2}s ago", .{secondsOf(ms)});
            }
            try out.append(arena, ')');
            if (info.progress.len > 0) {
                try out.print(arena, " \u{2014} {f}", .{std.unicode.fmtUtf8(info.progress)});
            }
        }
    }
    return .{ .text = out.items, .body = body };
}

fn formatReport(
    arena: Allocator,
    id: u32,
    report: Jobs.Report,
    override_line: ?[]const u8,
) !JobOutput {
    const tool_name = try protocol.dottedToolName(arena, report.tool);
    const elapsed = secondsOf(report.elapsed_ms);
    var line_buffer: [256]u8 = undefined;
    const line = override_line orelse if (report.status) |ended|
        try arena.print("[{s}{s}]", .{
            statusLine(&line_buffer, id, ended, elapsed),
            if (report.incomplete) Jobs.incomplete_note else "",
        })
    else
        try formatRunningLine(
            arena,
            try arena.print("job {d} is running", .{id}),
            report.elapsed_ms,
            report.since_activity_ms,
            report.progress,
        );
    const total = report.text.len + report.omitted;
    const shaped = try tools.CallOutput.shape(arena, report.text, total, &.{}, line, report.file);
    const file = report.file orelse Spilled{};
    return .{
        .text = shaped.text,
        .details_json = report.details_json,
        .failure = if (report.status == .failed) report.details_json else null,
        .output = shaped.output,
        .omitted = shaped.omitted,
        .file = if (report.file != null and file.failure == null) file.path else null,
        .file_bytes = file.bytes,
        .file_total = file.total,
        .body = if (report.body.len > 0 and shaped.omitted == 0 and report.file == null)
            report.body
        else
            &.{},
        .job = id,
        .tool = tool_name,
        .label = distinctLabel(report.label, report.tool, tool_name),
        .status = lifecycle(report.status),
        .elapsed = elapsed,
        .progress = if (report.progress.len > 0) report.progress else null,
        .active_ago = optionalSeconds(report.since_activity_ms),
    };
}

/// The most new output returned by one read.
const max_read = 50 * 1024;
const max_kept = 2 * max_read;
/// The most result text included directly in a job's end event.
pub const max_event_result = 16 * 1024;
/// The most ended jobs that one agent keeps.
pub const max_ended_jobs = 16;

pub const Jobs = struct {
    const State = struct {
        /// Insertion-ordered map from job id to job, so the oldest ended entry for
        /// an agent is its first ended match.
        entries: std.array_hash_map.Auto(u32, *Job) = .empty,
        next_id: u32 = 1,
        /// Maximum running background jobs across the session. Null means unlimited.
        max_running: ?u32 = null,
        /// Receives each job that ended, on the job's task. Set it with `listen`.
        ended: ?Ended = null,
        /// How many end reports are on their way to `ended`.
        sending: usize = 0,
        /// Set when an ephemeral agent waits for its jobs to settle or lose waiters.
        removal_waiting: bool = false,
        preparation_failed: bool = false,
    };

    gpa: Allocator,
    io: Io,
    /// Held briefly by job tasks and by callers that read or manage them.
    state: Locked(State) = .init(.{}),
    /// Set during graceful restart once non-yieldable work is clear so
    /// yieldable jobs unwind cleanly at their next leaf wait primitive.
    restart_yield: Latch = .{},
    preparation: Latch = .{},
    /// Set while a non-forced restart waits for jobs to reach safe wait points.
    watch_safe_wait: std.atomic.Value(bool) = .init(false),

    /// Callbacks invoked on job lifecycle events. Callbacks must copy any
    /// retained data and never block on `Jobs`.
    pub const Ended = struct {
        ctx: *anyopaque,
        send: *const fn (
            ctx: *anyopaque,
            agent_id: []const u8,
            tool: []const u8,
            id: u32,
            text: []const u8,
            body: tools.content.Body,
        ) void,
        /// When true, the receiver clears `notifying` via `markNotified(id)`
        /// when it handles the delivered event.
        ack_on_deliver: bool = false,
        on_start: ?*const fn (ctx: *anyopaque, entry: Snapshot) void = null,
        on_output: ?*const fn (
            ctx: *anyopaque,
            agent_id: []const u8,
            id: u32,
            call_id: []const u8,
            text: []const u8,
        ) void = null,
        on_progress: ?*const fn (
            ctx: *anyopaque,
            agent_id: []const u8,
            id: u32,
            seq: u64,
            call_id: []const u8,
            tool: []const u8,
            summary: []const u8,
            progress: []const u8,
        ) void = null,
        on_end: ?*const fn (
            ctx: *anyopaque,
            id: u32,
            status: Status,
            result: tools.content.Body,
            ended_ms: i64,
        ) void = null,
        on_remove: ?*const fn (ctx: *anyopaque, id: u32) void = null,
        on_settle: ?*const fn (ctx: *anyopaque) void = null,
        on_safe_wait: ?*const fn (ctx: *anyopaque) void = null,
        nested: ?NestedCallbacks = null,
    };

    pub const NestedCallbacks = struct {
        on_call: *const fn (
            ctx: *anyopaque,
            agent_id: []const u8,
            call: tools.CallEvent,
        ) void,
        on_start: *const fn (
            ctx: *anyopaque,
            agent_id: []const u8,
            call_id: []const u8,
            started_ms: i64,
            actions: []const tools.Action,
        ) void,
        on_result: *const fn (
            ctx: *anyopaque,
            agent_id: []const u8,
            result: tools.ResultEvent,
        ) void,
    };

    pub const Snapshot = struct {
        id: u32,
        agent_id: []const u8,
        call_id: []const u8,
        tool: []const u8,
        icon: ?[]const u8 = null,
        label: []const u8,
        progress: []const u8 = "",
        display: tools.content.Block = .{},
        started_ms: i64,
        status: ?Status = null,
        result: tools.content.Body = &.{},
        ended_ms: ?i64 = null,
    };

    pub const OutputTail = struct {
        id: u32,
        call_id: []const u8,
        text: []const u8,
    };

    pub const incomplete_note = "; output may be incomplete";

    pub const max_restart_args_bytes = 1024 * 1024;

    pub const Error = Allocator.Error || Io.ConcurrentError || error{
        TooManyJobs,
        InvalidId,
        MissingArguments,
        InvalidArguments,
        InvalidState,
        ArgumentsTooLarge,
    };

    /// Handle passed to a running background task.
    pub const Handle = struct {
        job: *Job,

        pub fn id(self: Handle) u32 {
            return self.job.id;
        }

        pub fn io(self: Handle) Io {
            return self.job.jobs.io;
        }

        /// Marks the stages of a staged call as ended. While a restart saves
        /// the job's last checkpoint, waits until the restart is cancelled or
        /// the job is stopped.
        pub fn finishStaged(self: Handle) void {
            const job = self.job;
            const jobs = job.jobs;
            while (true) {
                {
                    const guard = jobs.state.lock(jobs.io);
                    defer guard.unlock(jobs.io);
                    const saved = job.resumable and job.next_state.len > 0 and !job.cooperating;
                    if (!saved or job.stopping or !jobs.preparation.isSet()) {
                        job.steps_ended = true;
                        return;
                    }
                    job.park();
                }
                jobs.notifyPreparation();
                job.resume_work.waitUncancelable(jobs.io);
            }
        }

        pub fn cooperateHook(self: Handle) tools.Call.RestartPoint.CooperateHook {
            return .{ .ctx = self.job, .register = Job.registerWait };
        }

        /// Marks the call's continue stages as ended. Until the job ends, a
        /// restart still resumes it from the state of its last step.
        pub fn endStages(self: Handle) void {
            const jobs = self.job.jobs;
            const guard = jobs.state.lock(jobs.io);
            defer guard.unlock(jobs.io);
            self.job.steps_ended = true;
        }

        /// Drops the job's saved state after a failed step. A pending restart
        /// fails when the job is resumable, since it cannot save the job.
        pub fn discardCheckpoint(self: Handle) void {
            const jobs = self.job.jobs;
            const old_state, const old_output = blk: {
                const guard = jobs.state.lock(jobs.io);
                defer guard.unlock(jobs.io);
                const prev_state = self.job.next_state;
                const prev_output = self.job.next_output;
                self.job.next_state = "";
                self.job.next_output = "";
                if (self.job.resumable and jobs.preparation.isSet() and !self.job.stopping) {
                    guard.value.preparation_failed = true;
                }
                self.job.steps_ended = true;
                break :blk .{ prev_state, prev_output };
            };
            if (old_state.len > 0) jobs.gpa.free(old_state);
            if (old_output.len > 0) jobs.gpa.free(old_output);
        }

        pub const SetNextError = Allocator.Error || error{ StateTooLarge, ArgumentsTooLarge };

        /// Serializes the job's output, followed by the unfinished `line`, for
        /// `setNext`.
        pub fn saveOutput(self: Handle, arena: Allocator, line: []const u8) Allocator.Error![]const u8 {
            const jobs = self.job.jobs;
            const guard = jobs.state.lock(jobs.io);
            defer guard.unlock(jobs.io);
            return tools.CallOutput.saveTail(arena, self.job.kept.items, self.job.total, line);
        }

        /// Records the state and saved output of the call's current continue
        /// step. A restart resumes the job from it.
        pub fn setNext(self: Handle, state: []const u8, output: []const u8) SetNextError!void {
            if (self.job.args_json.len > max_restart_args_bytes) return error.ArgumentsTooLarge;
            if (state.len > tools.max_continue_state_bytes) return error.StateTooLarge;
            if (output.len > tools.CallOutput.max_saved_bytes) return error.StateTooLarge;
            const jobs = self.job.jobs;
            const copy_state = try jobs.gpa.dupe(u8, state);
            errdefer jobs.gpa.free(copy_state);
            const copy_output = if (output.len > 0) try jobs.gpa.dupe(u8, output) else "";
            const old_state, const old_output, const park = blk: {
                const guard = jobs.state.lock(jobs.io);
                defer guard.unlock(jobs.io);
                const prev_state = self.job.next_state;
                const prev_output = self.job.next_output;
                self.job.next_state = copy_state;
                self.job.next_output = copy_output;
                const park = (self.job.cooperating or self.job.resumable) and
                    jobs.preparation.isSet() and !self.job.stopping;
                self.job.cooperating = false;
                if (park) self.job.park();
                break :blk .{ prev_state, prev_output, park };
            };
            if (old_state.len > 0) jobs.gpa.free(old_state);
            if (old_output.len > 0) jobs.gpa.free(old_output);
            if (park) {
                jobs.notifyPreparation();
                self.job.resume_work.waitUncancelable(jobs.io);
            }
        }

        pub fn gpa(self: Handle) Allocator {
            return self.job.jobs.gpa;
        }

        pub fn abort(self: Handle) *Latch {
            return &self.job.abort;
        }

        pub fn append(self: Handle, bytes: []const u8) void {
            self.job.append(bytes);
        }

        pub fn setProgress(self: Handle, text: []const u8) void {
            self.job.setProgress(text);
        }
    };

    /// Result returned by a background task when it finishes.
    pub const Outcome = struct {
        completed: ?staged.Completed = null,
        details_json: []const u8 = "",
        status: Status,
        /// Optional final result text (shown in end event and `job__output`).
        text: []const u8 = "",
        /// Optional MIME-bundled body for UI display once ended.
        body: tools.content.Body = &.{},
        /// True when output may be incomplete (for example, pipe left open).
        incomplete: bool = false,
        /// Optional custom header line for the end event (text still capped at `max_event_result`).
        event_header: ?[]const u8 = null,
        /// The file that holds all of a long output.
        spilled: ?Spilled = null,
    };

    /// Generic background task specification registered with `Jobs.startTask`.
    pub const Task = struct {
        response: ?*Response = null,
        /// The job's id. Null for the next free id.
        id: ?u32 = null,
        /// Optional restart yield point checked dynamically for safe waits.
        restart_point: ?*const tools.Context.RestartPoint = null,
        resumable: bool = false,
        next_state: []const u8 = "",
        next_output: []const u8 = "",
        /// Tool input owned by `state` until `deinit`.
        args_json: []const u8 = "",
        tool: []const u8,
        icon: ?[]const u8 = null,
        label: []const u8,
        call_id: []const u8 = "",
        parent_id: ?[]const u8 = null,
        script: bool = false,
        started: Io.Timestamp,
        /// Output already produced before detaching into the background.
        seen: []const u8 = "",
        total: u64 = 0,
        /// Opaque state owned by the job until `deinit` runs when the job is freed.
        state: *anyopaque,
        run: *const fn (handle: Handle, state: *anyopaque) Outcome,
        deinit: *const fn (gpa: Allocator, io: Io, state: *anyopaque) void,
    };

    pub const Status = protocol.Job.Status;

    pub const Summary = struct {
        id: u32,
        agent_id: []const u8 = "",
        tool: []const u8,
        label: []const u8,
        progress: []const u8 = "",
        status: ?Status,
        elapsed_ms: u64,
        since_activity_ms: ?u64 = null,
    };

    pub const Inspect = struct {
        summary: Summary,
        output: []const u8,
    };

    pub const Report = struct {
        completed: ?staged.Completed = null,
        details_json: []const u8 = "",
        tool: []const u8,
        label: []const u8 = "",
        progress: []const u8 = "",
        /// The output since the last read, at most `max_read` bytes of its end.
        text: []const u8,
        /// How many bytes of that output were left out.
        omitted: u64,
        /// Null while the job runs.
        status: ?Status,
        /// Ended without reading the output pipe to EOF.
        incomplete: bool,
        elapsed_ms: u64,
        since_activity_ms: ?u64 = null,
        /// The file that keeps all of the output, or why it failed.
        file: ?Spilled = null,
        /// Optional MIME-bundled body returned by the underlying tool when finished.
        body: tools.content.Body = &.{},
    };

    pub const WaitOutcome = struct {
        report: Report,
        timed_out: bool,
        aborted: bool,
    };

    pub const StopResult = enum { stopped, not_found, not_running };

    pub fn init(gpa: Allocator, io: Io) Jobs {
        return .{ .gpa = gpa, .io = io };
    }

    /// Sets the maximum number of concurrently running jobs (null for unlimited).
    pub fn setMaxRunning(self: *Jobs, limit: ?u32) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.max_running = limit;
    }

    /// Returns whether another running job fits under `max_running`.
    pub fn hasCapacity(self: *Jobs) bool {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const limit = guard.value.max_running orelse return true;
        return runningCountLocked(guard.value) < limit;
    }

    fn runningCountLocked(state: *const State) u32 {
        var count: u32 = 0;
        for (state.entries.values()) |entry| {
            if (entry.status == null) count += 1;
        }
        return count;
    }

    /// Stops every running job, waits for all tasks to exit, and disconnects
    /// the listener. Safe to call more than once.
    pub fn shutdown(self: *Jobs) void {
        while (true) {
            const job = next: {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                if (guard.value.entries.count() == 0) break :next null;
                const entry = guard.value.entries.pop().?;
                stopLocked(self.io, entry.value);
                break :next entry.value;
            } orelse break;
            job.awaitAndDeinit(self.gpa, self.io);
        }
    }

    /// Ends every job that still runs and frees them all.
    pub fn deinit(self: *Jobs) void {
        self.shutdown();
        self.state.inner.entries.deinit(self.gpa);
        self.* = undefined;
    }

    fn callMeta(ctx: tools.Context, tool: *const tools.Tool) struct { label: []const u8, call_id: []const u8 } {
        return .{
            .label = if (ctx.call.call_summary.len > 0) ctx.call.call_summary else tool.name,
            .call_id = if (ctx.call.hidden) "" else ctx.call.call_id,
        };
    }

    /// Starts `tool` with `args_json` as a background job for the caller in
    /// `ctx`, returning the assigned job id.
    pub fn startCall(
        self: *Jobs,
        ctx: tools.Context,
        tool: *const tools.Tool,
        args_json: []const u8,
    ) Error!u32 {
        const meta = callMeta(ctx, tool);
        return self.startCallState(ctx, tool, args_json, .{
            .tool = tool.name,
            .label = meta.label,
            .call_id = meta.call_id,
        });
    }

    pub const Response = struct {
        /// Identifies the launch call and its hooks.
        pub const Parent = struct { id: []const u8, hooks: []const registry_mod.Hook };

        arena: Allocator,
        initial: ?tools.Result,
        parent: ?Parent = null,
        name: []const u8,
        result: tools.Result = undefined,

        pub fn launchEnvelope(arena: Allocator, value: []const u8, id: u32) Allocator.Error![]const u8 {
            return arena.print("{{\"job\":{d},\"result\":{s}}}", .{ id, value });
        }

        fn prepare(self: *Response, id: u32) Allocator.Error!void {
            const arena = self.arena;
            if (self.parent != null) {
                const paused: ?staged.Ended.Paused = if (self.initial) |first| staged.Ended.of(first).paused else null;
                var offer: results.Result = if (paused) |step|
                    step.offer orelse .{}
                else
                    .{ .content = .{
                        .text = try arena.print("started {s} in the background", .{self.name}),
                    } };
                offer.job = id;
                var ended: staged.Ended = .{ .completed = .{
                    .separator = if (paused) |step| step.separator else .none,
                    .outcome = .{ .success = offer },
                    .yielded = if (paused) |step| step.yielded else null,
                } };
                try ended.completed.separate(arena);
                self.result = try ended.toolResult(arena);
                return;
            }
            if (self.initial) |first| {
                const value = if (first.details_json.len != 0)
                    first.details_json
                else
                    try std.json.Stringify.valueAlloc(arena, first.text, .{});
                self.result = first;
                self.result.next = null;
                self.result.details_json = try launchEnvelope(arena, value, id);
                self.result.text = try arena.print("{s}{s}[job {d} continues in the background; " ++
                    "check or stop it with the job__* tools]", .{
                    first.text,
                    if (first.text.len > 0) "\n" else "",
                    id,
                });
            } else {
                self.result = .{
                    .text = try arena.print(
                        "[started job {d} ({s}) in the background; check or stop it with the job__* tools]",
                        .{ id, self.name },
                    ),
                    .details_json = try arena.print("{{\"job\":{d}}}", .{id}),
                    .summary = try content.role(arena, try arena.print("job {d}", .{id}), .muted),
                };
            }
        }
    };

    pub fn launch(
        self: *Jobs,
        ctx: tools.Context,
        tool: *const tools.Tool,
        args_json: []const u8,
        response: *Response,
    ) Error!void {
        const state = if (response.initial) |first| first.next orelse return error.InvalidState else "";
        const output = if (response.initial) |first| first.saved_output orelse "" else "";
        if (response.initial != null) try validateCheckpoint(self.gpa, args_json, state, output);
        const meta = callMeta(ctx, tool);
        _ = try self.startCallState(ctx, tool, args_json, .{
            .tool = tool.name,
            .label = meta.label,
            .call_id = meta.call_id,
            .next_state = state,
            .next_output = output,
            .response = response,
        });
    }

    /// A running job in a continue stage. A restart can resume it.
    pub const Continuing = struct {
        id: u32,
        tool: []const u8,
        label: []const u8,
        call_id: []const u8,
        parent_id: ?[]const u8 = null,
        script: bool = false,
        args_json: []const u8,
        state: []const u8,
        output: []const u8 = "",
        /// Whether the last continue stage has returned.
        steps_ended: bool = false,
    };

    /// Copies into `arena` the jobs of `agent_id` that are in a continue
    /// step, or whose last continue stage returned before their end reached
    /// the agent.
    pub fn continuing(self: *Jobs, arena: Allocator, agent_id: []const u8) Allocator.Error![]const Continuing {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        var out: std.ArrayList(Continuing) = .empty;
        for (guard.value.entries.values()) |job| {
            if (job.status != null and !job.notifying) continue;
            if (job.next_state.len == 0 or job.completingStaged()) continue;
            if (!std.mem.eql(u8, job.agent_id, agent_id)) continue;
            try out.append(arena, .{
                .id = job.id,
                .tool = try arena.dupe(u8, job.tool),
                .label = try arena.dupe(u8, job.label),
                .call_id = try arena.dupe(u8, job.call_id),
                .parent_id = try owned.dupe(arena, job.parent_id),
                .script = job.script,
                .args_json = try arena.dupe(u8, job.args_json),
                .state = try arena.dupe(u8, job.next_state),
                .output = try arena.dupe(u8, job.next_output),
                .steps_ended = job.steps_ended or job.status != null,
            });
        }
        return out.items;
    }

    /// Keeps new jobs from taking `id`, so that a job resumed later with
    /// `resumeCall` keeps it.
    pub fn reserveId(self: *Jobs, id: u32) void {
        if (id == 0 or id == std.math.maxInt(u32)) return;
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.next_id = @max(guard.value.next_id, id +| 1);
    }

    /// Starts a job with the id of `resumed` that runs the continue stage of
    /// `tool` from its saved state. Without `tool`, or when the tool has no
    /// continue stage, the job fails.
    pub fn resumeCall(self: *Jobs, ctx: tools.Context, tool: ?*const tools.Tool, resumed: Continuing) Error!u32 {
        if (resumed.id == 0 or resumed.id == std.math.maxInt(u32)) return error.InvalidId;
        try validateCheckpoint(self.gpa, resumed.args_json, resumed.state, resumed.output);
        const found = tool orelse &unavailable;
        var caller = ctx;
        caller.call.script = resumed.script;
        caller.call.call_id = resumed.call_id;
        return self.startCallState(caller, found, resumed.args_json, .{
            .id = resumed.id,
            .tool = resumed.tool,
            .label = resumed.label,
            .call_id = resumed.call_id,
            .parent_id = resumed.parent_id,
            .next_state = resumed.state,
            .next_output = resumed.output,
        });
    }

    pub fn validateCheckpoint(gpa: Allocator, args: ?[]const u8, state: []const u8, output: []const u8) Error!void {
        const input = args orelse return error.MissingArguments;
        if (input.len > max_restart_args_bytes) return error.ArgumentsTooLarge;
        if (state.len > tools.max_continue_state_bytes) return error.InvalidState;
        if (output.len > tools.CallOutput.max_saved_bytes) return error.InvalidState;
        if (!try std.json.validate(gpa, input)) return error.InvalidArguments;
        if (!try std.json.validate(gpa, state)) return error.InvalidState;
        if (output.len > 0 and !try std.json.validate(gpa, output)) return error.InvalidState;
    }

    const unavailable: tools.Tool = .{
        .name = "unavailable",
        .description = "",
        .parameters_json = "{}",
    };

    const CallLabels = struct {
        response: ?*Response = null,
        id: ?u32 = null,
        tool: []const u8,
        label: []const u8,
        call_id: []const u8,
        parent_id: ?[]const u8 = null,
        next_state: []const u8 = "",
        next_output: []const u8 = "",
    };

    fn startCallState(
        self: *Jobs,
        ctx: tools.Context,
        tool: *const tools.Tool,
        args_json: []const u8,
        labels: CallLabels,
    ) Error!u32 {
        const agent_id = ctx.env.metadata.agent_id orelse "";
        const state = try self.gpa.create(CallState);
        errdefer self.gpa.destroy(state);
        state.* = .{
            .arena = .init(self.gpa),
            .tool = tool,
            .ctx = undefined,
            .args_json = "",
            .restart_point = .{
                .pending = &self.restart_yield,
                .on_safe_wait = .{ .ctx = self, .notify = notifySafeWait },
            },
        };
        errdefer state.arena.deinit();
        try snapshotCall(state, ctx, args_json);
        errdefer state.ctx.release();
        const creator = if (labels.response) |response| response.parent else null;
        const call_id = if (tool.stage != null) labels.call_id else null;
        const parent = if (creator) |made| made.id else labels.parent_id orelse call_id;
        if (parent) |parent_id| try state.setParent(.{
            .id = parent_id,
            .hooks = if (creator) |made| made.hooks else &.{},
        });

        return self.startTask(agent_id, .{
            .id = labels.id,
            .response = labels.response,
            .restart_point = &state.restart_point,
            .resumable = state.ctx.env.resumable,
            .tool = labels.tool,
            .icon = tool.icon,
            .label = labels.label,
            .call_id = labels.call_id,
            .parent_id = if (parent != null) state.parent.id else null,
            .script = state.ctx.call.script,
            .args_json = state.args_json,
            .next_state = labels.next_state,
            .next_output = labels.next_output,
            .started = Io.Clock.awake.now(self.io),
            .state = state,
            .run = CallState.run,
            .deinit = CallState.deinit,
        });
    }

    /// Runs `tool` in the foreground while allowing `ctx.turn.?.detach` to move the
    /// in-flight call into a background job without restarting it.
    pub fn runDetachable(
        self: *Jobs,
        ctx: tools.Context,
        arena: Allocator,
        tool: *const tools.Tool,
        args_json: []const u8,
    ) tools.Result {
        return self.runForeground(ctx, arena, tool, args_json, .completed);
    }

    /// How a foreground call runs until it ends or moves to the background.
    pub const Foreground = union(enum) {
        completed,
        offer,
        staged: Stages,

        pub const Stages = struct {
            registry: registry_mod.Registry,
            made: registry_mod.Call,
            until: staged.Until,
        };

        fn run(
            self: Foreground,
            ctx: tools.Context,
            arena: Allocator,
            tool: *const tools.Tool,
            args_json: []const u8,
        ) tools.Result {
            return switch (self) {
                .completed => tool.run(ctx, arena, args_json),
                .offer => tool.runUntilOffer(ctx, arena, args_json),
                .staged => |stages| stages.registry.runStages(ctx, arena, tool, args_json, stages.made, stages.until),
            };
        }
    };

    pub fn runForeground(
        self: *Jobs,
        ctx: tools.Context,
        arena: Allocator,
        tool: *const tools.Tool,
        args_json: []const u8,
        foreground: Foreground,
    ) tools.Result {
        const turn = ctx.turn orelse return foreground.run(ctx, arena, tool, args_json);
        const detach = turn.detach orelse return foreground.run(ctx, arena, tool, args_json);
        const state = self.gpa.create(DetachState) catch return tools.fail(arena, "out of memory", .{});
        const started = Io.Clock.awake.now(self.io);
        state.init(self, tool, ctx, args_json, foreground, &self.restart_yield, .{
            .ctx = self,
            .notify = notifySafeWait,
        }) catch {
            self.gpa.destroy(state);
            return tools.fail(arena, "out of memory", .{});
        };
        var handed = false;
        defer if (!handed) state.destroy();

        state.worker = self.io.concurrent(DetachState.exec, .{state}) catch {
            return foreground.run(ctx, arena, tool, args_json);
        };
        state.has_worker = true;

        var wake: Io.Event = .unset;
        var done_listener: Latch.Listener = .{ .event = &wake };
        var abort_listener: Latch.Listener = .{ .event = &wake };
        var detach_listener: Latch.Listener = .{ .event = &wake };
        state.done.listen(self.io, &done_listener);
        defer state.done.unlisten(self.io, &done_listener);
        ctx.call.abort.listen(self.io, &abort_listener);
        defer ctx.call.abort.unlisten(self.io, &abort_listener);
        detach.listen(self.io, &detach_listener);
        defer detach.unlisten(self.io, &detach_listener);

        var detach_failed = false;
        while (!state.done.isSet()) {
            if (ctx.call.abort.isSet()) {
                if (ctx.call.stopped) |stopped| if (stopped.isSet()) state.stopped.set(self.io);
                state.abort.set(self.io);
            }
            if (detach.isSet() and !detach_failed and !ctx.call.abort.isSet()) {
                const moved = self.attachRunning(state, ctx, arena, tool, started);
                if (moved) |result| {
                    handed = true;
                    return result;
                } else |err| switch (err) {
                    error.TooManyJobs => {
                        detach_failed = true;
                        if (ctx.runtime) |rt| {
                            rt.notify(.warning, "cannot move call to background: maximum running jobs reached");
                        }
                    },
                    else => {
                        detach_failed = true;
                    },
                }
            }
            wake.reset();
            if (state.done.isSet()) break;
            if (ctx.call.abort.isSet() and !state.abort.isSet()) continue;
            if (detach.isSet() and !detach_failed and !ctx.call.abort.isSet()) continue;
            wake.waitUncancelable(self.io);
        }

        state.worker.await(self.io);
        state.has_worker = false;
        const raw = state.result orelse return tools.fail(arena, "out of memory", .{});
        return owned.dupe(arena, raw) catch tools.fail(arena, "out of memory", .{});
    }

    fn attachRunning(
        self: *Jobs,
        state: *DetachState,
        ctx: tools.Context,
        arena: Allocator,
        tool: *const tools.Tool,
        started: Io.Timestamp,
    ) Error!tools.Result {
        if (!self.hasCapacity()) return error.TooManyJobs;
        state.pauseForeground();
        errdefer state.resumeForeground();
        const seen_copy, const total = blk: {
            const guard = state.state.lock(self.io);
            defer guard.unlock(self.io);
            break :blk .{ try self.gpa.dupe(u8, guard.value.seen.items), guard.value.total };
        };
        defer self.gpa.free(seen_copy);

        const meta = callMeta(ctx, tool);
        const id = try self.startTask(ctx.env.metadata.agent_id orelse "", .{
            .restart_point = &state.call.restart_point,
            .resumable = state.call.ctx.env.resumable,
            .tool = tool.name,
            .icon = tool.icon,
            .label = meta.label,
            .call_id = meta.call_id,
            .parent_id = if (state.foreground == .staged) state.call.parent.id else null,
            .script = state.call.ctx.call.script,
            .args_json = state.call.args_json,
            .started = started,
            .seen = seen_copy,
            .total = total,
            .state = state,
            .run = DetachState.finishInJob,
            .deinit = DetachState.deinitFromJob,
        });
        state.detached.set(self.io);
        const elapsed_ns: u64 = @intCast(@max(started.untilNow(self.io, .awake).nanoseconds, 0));
        const seconds = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
        const status = arena.print(
            "[moved job {d} ({s}) to the background after {d:.2}s; check or stop it with the job__* tools]",
            .{ id, tool.name, seconds },
        ) catch "[moved to the background; check or stop it with the job__* tools]";
        const held = content.partialEnd(seen_copy);
        const shown = seen_copy[0 .. seen_copy.len - held];
        const text = if (shown.len > 0) blk: {
            const shaped = tools.CallOutput.shape(arena, shown, total -| held, &.{}, status, null) catch
                break :blk status;
            break :blk shaped.text;
        } else status;
        if (state.foreground == .staged) {
            const launched: staged.Ended = .{ .completed = .{
                .outcome = .{ .success = .{ .content = .{ .text = text }, .job = id } },
            } };
            return launched.toolResult(arena) catch .{ .text = text, .ended = launched };
        }
        const details_json = arena.print("{{\"job\":{d}}}", .{id}) catch "";
        const summary = content.role(arena, arena.print("job {d}", .{id}) catch "", .muted) catch &.{};
        return .{
            .text = text,
            .details_json = details_json,
            .summary = summary,
        };
    }

    /// Starts a generic background task for `agent_id`, returning its job id.
    /// On error, `task.state` is not freed (the caller retains ownership).
    pub fn startTask(self: *Jobs, agent_id: []const u8, task: Task) Error!u32 {
        const job = try self.gpa.create(Job);
        errdefer self.gpa.destroy(job);
        const owner = try self.gpa.dupe(u8, agent_id);
        errdefer self.gpa.free(owner);
        const call_id = try self.gpa.dupe(u8, task.call_id);
        errdefer self.gpa.free(call_id);
        const tool_name = try self.gpa.dupe(u8, task.tool);
        errdefer self.gpa.free(tool_name);
        const icon: ?[]const u8 = if (task.icon) |value| try self.gpa.dupe(u8, value) else null;
        errdefer if (icon) |value| self.gpa.free(value);
        const label = try self.gpa.dupe(u8, task.label);
        errdefer self.gpa.free(label);
        const next_state = if (task.next_state.len > 0) try self.gpa.dupe(u8, task.next_state) else "";
        errdefer if (next_state.len > 0) self.gpa.free(next_state);
        const next_output = if (task.next_output.len > 0) try self.gpa.dupe(u8, task.next_output) else "";
        errdefer if (next_output.len > 0) self.gpa.free(next_output);
        const elapsed_ns = @max(task.started.untilNow(self.io, .awake).nanoseconds, 0);
        const elapsed_ms: i64 = @intCast(@divTrunc(elapsed_ns, std.time.ns_per_ms));
        const started_ms = Io.Clock.real.now(self.io).toMilliseconds() - elapsed_ms;
        job.* = .{
            .jobs = self,
            .id = task.id orelse 0,
            .restart_point = task.restart_point,
            .resumable = task.resumable,
            .agent_id = owner,
            .call_id = call_id,
            .parent_id = task.parent_id,
            .script = task.script,
            .tool = tool_name,
            .icon = icon,
            .label = label,
            .args_json = task.args_json,
            .next_state = next_state,
            .next_output = next_output,
            .started = task.started,
            .last_activity = if (task.seen.len > 0) Io.Clock.awake.now(self.io) else null,
            .started_ms = started_ms,
            .state = task.state,
            .run_fn = task.run,
            .deinit_fn = task.deinit,
        };
        try job.kept.appendSlice(self.gpa, task.seen);
        errdefer job.kept.deinit(self.gpa);
        const initial_total = @max(task.total, task.seen.len);
        job.total = initial_total;
        job.read_to = initial_total - content.partialEnd(task.seen);

        const maybe_listener = try self.reserveSlot(job, task.response);
        const id = job.id;
        if (maybe_listener) |listener| {
            if (listener.on_start) |notify_start| {
                notify_start(listener.ctx, .{
                    .id = id,
                    .agent_id = job.agent_id,
                    .call_id = job.call_id,
                    .tool = job.tool,
                    .icon = job.icon,
                    .label = job.label,
                    .started_ms = job.started_ms,
                });
            }
            job.ready.set(self.io);
            self.finishSending();
        } else {
            job.ready.set(self.io);
        }
        return id;
    }

    /// Adds `job` to the table and starts its task. Returns the listener to
    /// notify of the start. Leaves `job.ready` unset so `startTask` notifies
    /// observers before the worker task can emit output or finish.
    fn reserveSlot(self: *Jobs, job: *Job, response: ?*Response) Error!?Ended {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.max_running) |limit| {
            if (runningCountLocked(guard.value) >= limit) return error.TooManyJobs;
        }
        try guard.value.entries.ensureUnusedCapacity(self.gpa, 1);
        const chosen = if (job.id != 0 and job.id != std.math.maxInt(u32) and !guard.value.entries.contains(job.id))
            job.id
        else
            guard.value.next_id;
        if (chosen == 0 or chosen == std.math.maxInt(u32) or guard.value.entries.contains(chosen)) {
            return error.InvalidId;
        }
        job.id = chosen;
        if (response) |reply| try reply.prepare(chosen);
        job.task = try self.io.concurrent(Job.runTask, .{job});
        job.has_task = true;
        guard.value.next_id = @max(guard.value.next_id, chosen +| 1);
        guard.value.entries.putAssumeCapacity(job.id, job);
        const ended = guard.value.ended orelse return null;
        if (ended.on_start == null) return null;
        guard.value.sending += 1;
        return ended;
    }

    /// Removes the oldest settled ended job of `agent_id` once it has more than
    /// `max_ended_jobs` ended jobs, preferring ones whose result was read.
    /// Never removes a job that is waited on or whose end event is in flight.
    fn evictLocked(state: *State, agent_id: []const u8) ?*Job {
        var count: u32 = 0;
        var oldest: ?u32 = null;
        var oldest_read: ?u32 = null;
        for (state.entries.keys(), state.entries.values()) |id, entry| {
            if (entry.status == null or !std.mem.eql(u8, entry.agent_id, agent_id)) continue;
            count += 1;
            if (!entry.settled or entry.waiters > 0 or entry.notifying) continue;
            if (oldest == null) oldest = id;
            if (oldest_read == null and entry.result_read) oldest_read = id;
        }
        if (count <= max_ended_jobs) return null;
        const victim = oldest_read orelse oldest orelse return null;
        return state.entries.fetchOrderedRemove(victim).?.value;
    }

    /// Whether `agent_id` has any job that cannot yet be removed (running,
    /// unsettled, notifying, or waited on). Marks the table so `on_settle`
    /// fires once a job settles or drops its last waiter.
    pub fn hasBusy(self: *Jobs, agent_id: []const u8) bool {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        if (!hasBusyLocked(guard.value, agent_id)) return false;
        guard.value.removal_waiting = true;
        return true;
    }

    fn hasBusyLocked(state: *const State, agent_id: []const u8) bool {
        for (state.entries.values()) |job| {
            if (!std.mem.eql(u8, job.agent_id, agent_id)) continue;
            if (job.status == null or !job.settled or job.waiters > 0 or job.notifying) return true;
        }
        return false;
    }

    /// Removes all ended jobs of `agent_id` without calling `on_remove` when
    /// none are running, unsettled, notifying, or waited on. Returns false and
    /// arms `on_settle` without removing any job if any entry is still busy.
    pub fn tryRemoveFor(self: *Jobs, agent_id: []const u8) bool {
        while (true) {
            var victims: [16]*Job = undefined;
            var count: usize = 0;
            {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                if (hasBusyLocked(guard.value, agent_id)) {
                    guard.value.removal_waiting = true;
                    return false;
                }
                while (count < victims.len) {
                    var found: ?u32 = null;
                    for (guard.value.entries.keys(), guard.value.entries.values()) |id, job| {
                        if (!std.mem.eql(u8, job.agent_id, agent_id)) continue;
                        found = id;
                        break;
                    }
                    const id = found orelse break;
                    const entry = guard.value.entries.fetchOrderedRemove(id) orelse unreachable;
                    victims[count] = entry.value;
                    count += 1;
                }
            }
            for (victims[0..count]) |victim| victim.awaitAndDeinit(self.gpa, self.io);
            if (count < victims.len) return true;
        }
    }

    fn evictAgent(self: *Jobs, agent_id: []const u8, settle: ?*Job) void {
        var settled_listener: ?Ended = null;
        while (true) {
            var listener: ?Ended = null;
            const victim = removed: {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                const evicted = evictLocked(guard.value, agent_id) orelse {
                    if (settle) |job| {
                        job.settled = true;
                        if (guard.value.removal_waiting) {
                            guard.value.removal_waiting = false;
                            if (guard.value.ended) |ended| {
                                if (ended.on_settle != null) {
                                    guard.value.sending += 1;
                                    settled_listener = ended;
                                }
                            }
                        }
                    }
                    break :removed null;
                };
                if (guard.value.ended) |ended| {
                    if (ended.on_remove != null) {
                        guard.value.sending += 1;
                        listener = ended;
                    }
                }
                break :removed evicted;
            };
            const target = victim orelse break;
            if (listener) |ended| {
                if (ended.on_remove) |on_remove| on_remove(ended.ctx, target.id);
                self.finishSending();
            }
            target.awaitAndDeinit(self.gpa, self.io);
        }
        if (settled_listener) |ended| {
            if (ended.on_settle) |on_settle| on_settle(ended.ctx);
            self.finishSending();
        }
    }

    fn finishSending(self: *Jobs) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.sending -= 1;
        if (guard.value.sending == 0) guard.broadcast(self.io);
    }

    fn findFor(state: *const State, agent_id: []const u8, id: u32) ?*Job {
        const job = state.entries.get(id) orelse return null;
        if (!std.mem.eql(u8, job.agent_id, agent_id)) return null;
        return job;
    }

    /// Sets the receiver for each job that ends, or none. Returns once no
    /// report is on its way to the one before.
    pub fn listen(self: *Jobs, ended: ?Ended) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.ended = ended;
        while (guard.value.sending > 0) guard.waitUncancelable(self.io);
    }

    /// Lists all jobs started by `agent_id`, in creation order.
    pub fn list(self: *Jobs, arena: Allocator, agent_id: []const u8) Allocator.Error![]Summary {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        var items: std.ArrayList(Summary) = .empty;
        for (guard.value.entries.values()) |job| {
            if (!std.mem.eql(u8, job.agent_id, agent_id)) continue;
            try items.append(arena, try job.summary(arena, self.io));
        }
        return items.items;
    }

    /// Lists all jobs started by any agent in `agent_ids`, in creation order.
    pub fn listForAgents(self: *Jobs, arena: Allocator, agent_ids: []const []const u8) Allocator.Error![]Summary {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        var items: std.ArrayList(Summary) = .empty;
        for (guard.value.entries.values()) |job| {
            const matched = for (agent_ids) |id| {
                if (std.mem.eql(u8, job.agent_id, id)) break true;
            } else false;
            if (!matched) continue;
            try items.append(arena, try job.summary(arena, self.io));
        }
        return items.items;
    }

    /// Returns a non-destructive snapshot of job `id`, or null if unknown.
    pub fn inspectById(self: *Jobs, arena: Allocator, id: u32) Allocator.Error!?Inspect {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const job = guard.value.entries.get(id) orelse return null;
        const output = try job.snapshotOutput(arena);
        return .{
            .summary = try job.summary(arena, self.io),
            .output = output,
        };
    }

    /// Status summary for job `id` if it belongs to `agent_id`.
    pub fn statusOf(self: *Jobs, arena: Allocator, agent_id: []const u8, id: u32) Allocator.Error!?Summary {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const job = findFor(guard.value, agent_id, id) orelse return null;
        return try job.summary(arena, self.io);
    }

    /// Returns a non-destructive snapshot of job `id` (summary plus buffered
    /// output or result text without advancing the incremental read cursor), or
    /// null if no such job belongs to `agent_id`.
    pub fn inspect(self: *Jobs, arena: Allocator, agent_id: []const u8, id: u32) Allocator.Error!?Inspect {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const job = findFor(guard.value, agent_id, id) orelse return null;
        const output = try job.snapshotOutput(arena);
        return .{
            .summary = try job.summary(arena, self.io),
            .output = output,
        };
    }

    /// Returns incremental output and status for job `id` since the last read,
    /// or null if no such job belongs to `agent_id`.
    pub fn read(self: *Jobs, arena: Allocator, agent_id: []const u8, id: u32) Allocator.Error!?Report {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const job = findFor(guard.value, agent_id, id) orelse return null;
        return try job.readLocked(arena, self.io, .output);
    }

    /// Waits for job `id` to end, up to `timeout_ms` milliseconds or until
    /// `abort` is set, then reads its report. Returns null if no such job
    /// belongs to `agent_id`.
    pub fn wait(
        self: *Jobs,
        arena: Allocator,
        agent_id: []const u8,
        id: u32,
        timeout_ms: u64,
        abort: *Latch,
        restart: ?*tools.Context.RestartPoint,
    ) Allocator.Error!?WaitOutcome {
        const job = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            const found = findFor(guard.value, agent_id, id) orelse return null;
            if (found.status != null) {
                return .{
                    .report = try found.readLocked(arena, self.io, .wait),
                    .timed_out = false,
                    .aborted = false,
                };
            }
            found.waiters += 1;
            break :blk found;
        };

        var wake: Io.Event = .unset;
        var on_done: Latch.Listener = .{ .event = &wake };
        var on_abort: Latch.Listener = .{ .event = &wake };
        var on_restart: Latch.Listener = .{ .event = &wake };
        job.done.listen(self.io, &on_done);
        abort.listen(self.io, &on_abort);
        defer abort.unlisten(self.io, &on_abort);
        const restart_latch = if (restart) |rp| rp.pending else null;
        if (restart_latch) |latch| latch.listen(self.io, &on_restart);
        defer if (restart_latch) |latch| latch.unlisten(self.io, &on_restart);
        if (restart_latch != null) if (restart) |rp| rp.enterSafeWait();
        defer if (restart_latch != null) if (restart) |rp| rp.leaveSafeWait();

        const timeout: Io.Timeout = .{
            .duration = .{ .raw = .fromMilliseconds(@intCast(timeout_ms)), .clock = .awake },
        };
        const timed_out = if (wake.waitTimeout(self.io, timeout)) false else |err| switch (err) {
            error.Timeout => true,
            error.Canceled => false,
        };
        job.done.unlisten(self.io, &on_done);

        var settled_listener: ?Ended = null;
        const result: WaitOutcome = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            job.waiters -= 1;
            if (job.waiters == 0 and job.status != null and guard.value.removal_waiting) {
                guard.value.removal_waiting = false;
                if (guard.value.ended) |ended| {
                    if (ended.on_settle != null) {
                        guard.value.sending += 1;
                        settled_listener = ended;
                    }
                }
            }
            const report = try job.readLocked(arena, self.io, .wait);
            const restarted = report.status == null and !abort.isSet() and
                if (restart) |rp| rp.isPending() else false;
            if (restarted) restart.?.markYielded(self.io, "job__wait");
            break :blk .{
                .report = report,
                .timed_out = timed_out and report.status == null and !restarted,
                .aborted = (abort.isSet() or restarted) and report.status == null,
            };
        };
        if (settled_listener) |ended| {
            if (ended.on_settle) |on_settle| on_settle(ended.ctx);
            self.finishSending();
        }
        if (result.report.status != null) self.evictAgent(agent_id, null);
        return result;
    }

    /// Clears the in-flight notification flag for job `id` once its end event
    /// is handled by the loop, and evicts excess settled jobs for that agent.
    /// Writes evicted job IDs into `removed` without calling `on_remove` so
    /// callers on the event-loop thread can broadcast removals directly.
    pub fn markNotified(self: *Jobs, id: u32, removed: []u32) []const u32 {
        var victims: [16]*Job = undefined;
        var count: usize = 0;
        {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            const job = guard.value.entries.get(id) orelse return removed[0..0];
            job.notifying = false;
            const limit = @min(victims.len, removed.len);
            while (count < limit) {
                const victim = evictLocked(guard.value, job.agent_id) orelse break;
                victims[count] = victim;
                removed[count] = victim.id;
                count += 1;
            }
        }
        for (victims[0..count]) |victim| victim.awaitAndDeinit(self.gpa, self.io);
        return removed[0..count];
    }

    pub const UpdatedProgress = struct {
        agent: []const u8,
        job_id: u32,
        seq: u64,
        call_id: []const u8,
        tool: []const u8,
        summary: []const u8,
        text: []const u8,

        pub fn deinit(self: UpdatedProgress, gpa: Allocator) void {
            gpa.free(self.agent);
            gpa.free(self.call_id);
            gpa.free(self.tool);
            gpa.free(self.summary);
            gpa.free(self.text);
        }
    };

    pub const ProgressUpdateResult = union(enum) {
        updated: UpdatedProgress,
        unchanged,
        gone,
    };

    /// Updates live progress text for running job `id` without invoking `ended.on_progress`.
    /// Callers on the event-loop thread use this to avoid posting back to their own queue.
    pub fn updateProgress(
        self: *Jobs,
        gpa: Allocator,
        id: u32,
        raw: []const u8,
    ) Allocator.Error!ProgressUpdateResult {
        const clean = std.mem.trim(u8, std.mem.sliceTo(raw, '\n'), " \t\r");
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const job = guard.value.entries.get(id) orelse return .gone;
        if (job.status != null) return .gone;
        const seq = job.applyProgressLocked(clean, false) orelse return .unchanged;
        const agent = try gpa.dupe(u8, job.agent_id);
        errdefer gpa.free(agent);
        const call_id = try gpa.dupe(u8, job.call_id);
        errdefer gpa.free(call_id);
        const tool = try gpa.dupe(u8, job.tool);
        errdefer gpa.free(tool);
        const summary = try gpa.dupe(u8, job.label);
        errdefer gpa.free(summary);
        const text = if (clean.len > 0) try gpa.dupe(u8, clean) else "";
        return .{ .updated = .{
            .agent = agent,
            .job_id = job.id,
            .seq = seq,
            .call_id = call_id,
            .tool = tool,
            .summary = summary,
            .text = text,
        } };
    }

    /// Updates live progress text for running job `id` and notifies the listener.
    pub fn setProgress(self: *Jobs, id: u32, raw: []const u8) void {
        const clean = std.mem.trim(u8, std.mem.sliceTo(raw, '\n'), " \t\r");
        var listener: ?Ended = null;
        var seq: u64 = 0;
        var agent_copy: []const u8 = "";
        var call_copy: []const u8 = "";
        var tool_copy: []const u8 = "";
        var label_copy: []const u8 = "";
        var progress_copy: []const u8 = "";
        {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            const job = guard.value.entries.get(id) orelse return;
            seq = job.applyProgressLocked(clean, true) orelse return;
            if (guard.value.ended) |ended| {
                if (ended.on_progress != null) {
                    agent_copy = if (job.agent_id.len > 0) self.gpa.dupe(u8, job.agent_id) catch "" else "";
                    call_copy = if (job.call_id.len > 0) self.gpa.dupe(u8, job.call_id) catch "" else "";
                    tool_copy = if (job.tool.len > 0) self.gpa.dupe(u8, job.tool) catch "" else "";
                    label_copy = if (job.label.len > 0) self.gpa.dupe(u8, job.label) catch "" else "";
                    progress_copy = if (job.progress.len > 0) self.gpa.dupe(u8, job.progress) catch "" else "";
                    guard.value.sending += 1;
                    listener = ended;
                }
            }
        }
        defer {
            if (agent_copy.len > 0) self.gpa.free(agent_copy);
            if (call_copy.len > 0) self.gpa.free(call_copy);
            if (tool_copy.len > 0) self.gpa.free(tool_copy);
            if (label_copy.len > 0) self.gpa.free(label_copy);
            if (progress_copy.len > 0) self.gpa.free(progress_copy);
        }
        if (listener) |ended| {
            ended.on_progress.?(
                ended.ctx,
                agent_copy,
                id,
                seq,
                call_copy,
                tool_copy,
                label_copy,
                progress_copy,
            );
            self.finishSending();
        }
    }

    /// Stores a rendered display block for running job `id` when `seq` still matches.
    pub fn setDisplay(self: *Jobs, id: u32, seq: u64, display: tools.content.Block) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const job = guard.value.entries.get(id) orelse return;
        if (job.status != null or job.progress_seq != seq) return;
        const owned_block = if (display.text.len > 0) display.dupe(self.gpa) catch return else tools.content.Block{};
        job.display.deinit(self.gpa);
        job.display = owned_block;
    }

    /// Snapshots every job currently in the table (running and ended), oldest first.
    pub fn snapshot(self: *Jobs, arena: Allocator) Allocator.Error![]Snapshot {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const items = try arena.alloc(Snapshot, guard.value.entries.count());
        for (guard.value.entries.values(), items) |job, *slot| {
            slot.* = .{
                .id = job.id,
                .agent_id = try arena.dupe(u8, job.agent_id),
                .call_id = try arena.dupe(u8, job.call_id),
                .tool = try arena.dupe(u8, job.tool),
                .icon = if (job.icon) |value| try arena.dupe(u8, value) else null,
                .label = try arena.dupe(u8, job.label),
                .progress = try arena.dupe(u8, job.progress),
                .display = try job.display.dupe(arena),
                .started_ms = job.started_ms,
                .status = job.status,
                .result = try tools.content.dupeBody(arena, job.end_body),
                .ended_ms = job.ended_ms,
            };
        }
        return items;
    }

    /// Returns the buffered output tail for every running job started by `agent_id`.
    pub fn runningOutputs(
        self: *Jobs,
        arena: Allocator,
        agent_id: []const u8,
        max_bytes: usize,
    ) Allocator.Error![]OutputTail {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        var items: std.ArrayList(OutputTail) = .empty;
        for (guard.value.entries.values()) |job| {
            if (job.status != null or !std.mem.eql(u8, job.agent_id, agent_id)) continue;
            if (job.kept.items.len == 0) continue;
            const tail = job.kept.items[protocol.outputTail(job.kept.items, max_bytes)..];
            try items.append(arena, .{
                .id = job.id,
                .call_id = try arena.dupe(u8, job.call_id),
                .text = try arena.dupe(u8, tail),
            });
        }
        return items.items;
    }

    /// Stops job `id` regardless of which agent started it.
    pub fn stopById(self: *Jobs, id: u32) StopResult {
        return self.stopMatch(null, id);
    }

    /// Stops job `id` if it belongs to `agent_id` and is still running.
    pub fn stop(self: *Jobs, agent_id: []const u8, id: u32) StopResult {
        return self.stopMatch(agent_id, id);
    }

    fn stopMatch(self: *Jobs, agent_id: ?[]const u8, id: u32) StopResult {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const job = if (agent_id) |owner| findFor(guard.value, owner, id) else guard.value.entries.get(id);
        const found = job orelse return .not_found;
        if (found.status != null) return .not_running;
        stopLocked(self.io, found);
        return .stopped;
    }

    pub fn prepare(self: *Jobs) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        if (!self.preparation.isSet()) self.preparation.set(self.io);
    }

    pub fn cancelPreparation(self: *Jobs) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        self.preparation.clear(self.io);
        guard.value.preparation_failed = false;
        for (guard.value.entries.values()) |job| {
            if (!job.parked) continue;
            job.parked = false;
            job.resume_work.set(self.io);
        }
    }

    pub fn preparationFailed(self: *Jobs) bool {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        return guard.value.preparation_failed;
    }

    /// Signals yieldable background jobs to unwind cleanly at their next leaf
    /// wait primitive when `active` is true, or clears the signal when false.
    pub fn setRestartYield(self: *Jobs, active: bool) void {
        if (active) {
            self.restart_yield.set(self.io);
        } else {
            self.restart_yield.clear(self.io);
        }
    }

    /// Enables or disables `on_safe_wait` notifications when running jobs enter
    /// a restart-safe wait primitive.
    pub fn setWatchSafeWait(self: *Jobs, active: bool) void {
        self.watch_safe_wait.store(active, .release);
    }

    fn notifySafeWait(raw: *anyopaque) void {
        const self: *Jobs = @ptrCast(@alignCast(raw));
        if (self.restart_yield.isSet()) return;
        self.notifyPreparation();
    }

    fn notifyPreparation(self: *Jobs) void {
        if (!self.watch_safe_wait.load(.acquire)) return;
        const listener = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            const ended = guard.value.ended orelse return;
            if (ended.on_safe_wait == null) return;
            guard.value.sending += 1;
            break :blk ended;
        };
        defer self.finishSending();
        if (listener.on_safe_wait) |cb| cb(listener.ctx);
    }

    /// Running jobs that are neither in a continue stage nor parked in a
    /// restart-safe wait primitive.
    pub fn runningNonYieldable(self: *Jobs) usize {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        var count: usize = 0;
        for (guard.value.entries.values()) |job| {
            if (job.status != null and !job.notifying) continue;
            if (job.cooperating or job.completingStaged()) {
                count += 1;
                continue;
            }
            if (job.next_state.len > 0) continue;
            if (job.status == null) if (job.restart_point) |rp| if (rp.inSafeWait()) continue;
            count += 1;
        }
        return count;
    }

    /// How many jobs still run across all agents (including ones whose end
    /// event is still being delivered).
    pub fn running(self: *Jobs) usize {
        return self.runningCount(null, .{});
    }

    /// Running jobs that a restart cannot resume: the jobs not in a continue
    /// step. Completing jobs whose end event is in flight still count.
    pub fn runningUnresumable(self: *Jobs) usize {
        return self.runningCount(null, .{ .exclude_continuing = true });
    }

    /// How many jobs started by `agent_id` still run (including ones whose end
    /// event is still being delivered).
    pub fn runningFor(self: *Jobs, agent_id: []const u8) usize {
        return self.runningCount(agent_id, .{});
    }

    /// How many jobs started by `agent_id` have not ended yet.
    pub fn activeFor(self: *Jobs, agent_id: []const u8) usize {
        return self.runningCount(agent_id, .{ .include_notifying = false });
    }

    const CountFilter = struct {
        exclude_continuing: bool = false,
        include_notifying: bool = true,
    };

    fn runningCount(self: *Jobs, agent_id: ?[]const u8, filter: CountFilter) usize {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        var count: usize = 0;
        for (guard.value.entries.values()) |job| {
            if (job.status != null and (!filter.include_notifying or !job.notifying)) continue;
            if (filter.exclude_continuing and job.next_state.len > 0 and
                !job.cooperating and !job.completingStaged()) continue;
            if (agent_id) |owner| if (!std.mem.eql(u8, job.agent_id, owner)) continue;
            count += 1;
        }
        return count;
    }

    /// Stops every running job started by `agent_id`. Their ends reach
    /// `on_end` but not `send`, so they wake no agent.
    pub fn stopFor(self: *Jobs, agent_id: []const u8) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        for (guard.value.entries.values()) |job| {
            if (job.status != null or !std.mem.eql(u8, job.agent_id, agent_id)) continue;
            job.quiet = true;
            stopLocked(self.io, job);
        }
    }

    /// Stops every running background job.
    pub fn stopAll(self: *Jobs) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        for (guard.value.entries.values()) |job| {
            if (job.status != null) continue;
            stopLocked(self.io, job);
        }
    }

    fn stopLocked(io: Io, job: *Job) void {
        if (job.status != null) return;
        job.stopping = true;
        job.parked = false;
        job.abort.set(io);
        job.resume_work.set(io);
    }
};

const CallState = struct {
    arena: std.heap.ArenaAllocator,
    tool: *const tools.Tool,
    ctx: tools.Context,
    args_json: []const u8,
    restart_point: tools.Context.RestartPoint,
    parent: Jobs.Response.Parent = .{ .id = "", .hooks = &.{} },
    completion_id: []u8 = &.{},

    fn setParent(self: *CallState, parent: Jobs.Response.Parent) Allocator.Error!void {
        const arena = self.arena.allocator();
        self.parent = .{
            .id = try arena.dupe(u8, parent.id),
            .hooks = try arena.dupe(registry_mod.Hook, parent.hooks),
        };
        self.completion_id = try arena.alloc(u8, parent.id.len + "/job-4294967295".len);
    }

    fn registry(self: *const CallState) registry_mod.Registry {
        if (self.ctx.runtime) |rt| if (rt.tools) |available| return available.registry.*;
        var hooks_only: registry_mod.Registry = .empty;
        hooks_only.hooks = self.parent.hooks;
        return hooks_only;
    }

    fn useCompletionId(self: *CallState, handle: Jobs.Handle) void {
        self.ctx.call.call_id = std.mem.print(self.completion_id, "{s}/job-{d}", .{ self.parent.id, handle.id() }) catch
            unreachable;
    }

    fn run(handle: Jobs.Handle, raw: *anyopaque) Jobs.Outcome {
        const self: *CallState = @ptrCast(@alignCast(raw));
        self.restart_point.cooperate = if (self.ctx.env.resumable) handle.cooperateHook() else null;
        self.ctx.call.abort = handle.abort();
        self.ctx.call.restart = &self.restart_point;
        self.ctx.call.background = true;
        self.ctx.call.job_id = handle.id();
        self.ctx.call.checkpoint_wait = self.ctx.env.resumable;
        self.ctx.call.output = .{ .ctx = handle.job, .send = Job.sendOutput };
        self.ctx.call.progress = .{ .ctx = handle.job, .set = Job.sendProgress };
        self.ctx.call.nested = .{
            .ctx = handle.job,
            .on_call = Job.sendNestedCall,
            .on_start = Job.sendNestedStart,
            .on_result = Job.sendNestedResult,
        };
        const arena = self.arena.allocator();
        const result = if (self.tool.stage != null) blk: {
            if (tools.CallOutput.savedText(arena, handle.job.next_output) catch null) |text| handle.job.append(text);
            self.useCompletionId(handle);
            const state = if (handle.job.next_state.len != 0) handle.job.next_state else null;
            break :blk self.registry().runJob(self.ctx, arena, self.tool, self.args_json, state, handle);
        } else if (self.tool == &Jobs.unavailable)
            tools.fail(arena, "cannot resume: the tool {s} is not available", .{handle.job.tool})
        else if (handle.job.next_state.len > 0) blk: {
            const state = arena.dupe(u8, handle.job.next_state) catch return .{ .status = .failed };
            const output = if (handle.job.next_output.len > 0)
                arena.dupe(u8, handle.job.next_output) catch return .{ .status = .failed }
            else
                "";
            if (tools.CallOutput.savedText(arena, output) catch null) |text| handle.job.append(text);
            break :blk self.tool.drive(self.ctx, arena, self.args_json, .{
                .state = state,
                .output = output,
            }, handle);
        } else self.tool.drive(self.ctx, arena, self.args_json, null, handle);
        return CallState.outcome(self.arena.allocator(), handle, &self.restart_point, result);
    }

    fn outcome(
        arena: Allocator,
        handle: Jobs.Handle,
        restart_point: *tools.Context.RestartPoint,
        result: tools.Result,
    ) Jobs.Outcome {
        const shown = result.rest != null or handle.job.hasOutput();
        if (result.rest) |rest| {
            handle.job.append(rest);
        } else if (shown) {
            handle.job.appendLine(result.text);
        }
        const text = if (shown) "" else result.text;
        if (!handle.abort().isSet() and restart_point.didYield()) {
            const header = formatRestartYieldHeader(arena, handle.io(), handle.job, restart_point);
            return .{
                .status = .stopped,
                .text = text,
                .completed = if (result.ended) |ended| ended.completed else null,
                .body = result.body,
                .incomplete = result.incomplete,
                .event_header = header,
                .spilled = result.spilled,
            };
        }
        const status: Jobs.Status = if (handle.abort().isSet())
            .stopped
        else if (result.is_error)
            .failed
        else
            .completed;
        return .{
            .status = status,
            .text = text,
            .completed = if (result.ended) |ended| ended.completed else null,
            .details_json = if (result.is_error)
                result.failure()
            else if (!result.has_result)
                ""
            else if (result.details_json.len > 0)
                result.details_json
            else
                std.json.Stringify.valueAlloc(arena, result.text, .{}) catch return .{ .status = .failed },
            .body = result.body,
            .incomplete = result.incomplete,
            .spilled = result.spilled,
        };
    }

    fn deinit(gpa: Allocator, _: Io, raw: *anyopaque) void {
        const self: *CallState = @ptrCast(@alignCast(raw));
        self.ctx.release();
        self.arena.deinit();
        gpa.destroy(self);
    }
};

const DetachState = struct {
    foreground: Jobs.Foreground,
    jobs: *Jobs,
    gpa: Allocator,
    io: Io,
    call: CallState,
    abort: Latch = .{},
    stopped: Latch = .{},
    detached: Latch = .{},
    done: Latch = .{},
    worker: Io.Future(void) = undefined,
    has_worker: bool = false,
    result: ?tools.Result = null,
    state: Locked(State) = .init(.{}),

    const State = struct {
        fg_alive: bool = true,
        fg_active: u32 = 0,
        fg_output: ?tools.Output = null,
        fg_progress: ?tools.Progress = null,
        fg_nested: ?tools.Nested = null,
        fg_turn: ?tools.Turn = null,
        job: ?*Job = null,
        seen: std.ArrayList(u8) = .empty,
        pending_after_snapshot: std.ArrayList(u8) = .empty,
        total: u64 = 0,
        snapshotted: bool = false,
    };

    fn init(
        self: *DetachState,
        jobs: *Jobs,
        tool: *const tools.Tool,
        ctx: tools.Context,
        args_json: []const u8,
        foreground: Jobs.Foreground,
        restart_pending: *const Latch,
        on_safe_wait: tools.Context.RestartPoint.WaitHook,
    ) Allocator.Error!void {
        const gpa = jobs.gpa;
        const io = jobs.io;
        self.* = .{
            .foreground = foreground,
            .jobs = jobs,
            .gpa = gpa,
            .io = io,
            .call = .{
                .arena = .init(gpa),
                .tool = tool,
                .ctx = undefined,
                .args_json = "",
                .restart_point = .{
                    .pending = restart_pending,
                    .on_safe_wait = on_safe_wait,
                },
            },
            .state = .init(.{
                .fg_output = ctx.call.output,
                .fg_progress = ctx.call.progress,
                .fg_nested = ctx.call.nested,
                .fg_turn = ctx.turn,
            }),
        };
        errdefer self.call.arena.deinit();
        try snapshotCall(&self.call, ctx, args_json);
        errdefer self.call.ctx.release();
        self.call.ctx.call.background = false;
        self.call.ctx.call.in_background = ctx.call.in_background;
        self.call.ctx.call.abort = &self.abort;
        self.call.ctx.call.stopped = &self.stopped;
        self.call.ctx.call.detached = &self.detached;
        self.call.ctx.call.restart = &self.call.restart_point;
        if (ctx.turn) |turn| {
            var proxied: tools.Turn = .{};
            if (turn.activity != null) proxied.activity = .{ .ctx = self, .set = setActivity };
            if (turn.cd != null) proxied.cd = .{ .ctx = self, .change = changeCd };
            self.call.ctx.turn = proxied;
        }
        self.call.ctx.call.output = .{ .ctx = self, .send = sendOutput };
        self.call.ctx.call.progress = .{ .ctx = self, .set = sendProgress };
        self.call.ctx.call.nested = .{
            .ctx = self,
            .on_call = sendNestedCall,
            .on_start = sendNestedStart,
            .on_result = sendNestedResult,
        };
        switch (self.foreground) {
            .completed, .offer => {},
            .staged => |*stages| {
                const arena = self.call.arena.allocator();
                try self.call.setParent(.{ .id = stages.made.id, .hooks = stages.registry.hooks });
                stages.registry = self.call.registry();
                stages.made.id = self.call.parent.id;
                stages.made.name = tool.name;
                stages.made.args_json = try arena.dupe(u8, stages.made.args_json);
                stages.made.run = self.call.ctx.env.metadata;
                stages.made.abort = &self.abort;
            },
        }
    }

    fn destroy(self: *DetachState) void {
        if (self.has_worker) {
            self.abort.set(self.io);
            self.worker.await(self.io);
            self.has_worker = false;
        }
        self.call.ctx.release();
        self.state.inner.seen.deinit(self.gpa);
        self.state.inner.pending_after_snapshot.deinit(self.gpa);
        self.call.arena.deinit();
        self.gpa.destroy(self);
    }

    fn deinitFromJob(_: Allocator, _: Io, raw: *anyopaque) void {
        const self: *DetachState = @ptrCast(@alignCast(raw));
        self.destroy();
    }

    fn exec(self: *DetachState) void {
        self.result = self.foreground.run(
            self.call.ctx,
            self.call.arena.allocator(),
            self.call.tool,
            self.call.args_json,
        );
        self.done.set(self.io);
    }

    fn pauseForeground(self: *DetachState) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.fg_alive = false;
        guard.value.snapshotted = true;
        while (guard.value.fg_active > 0) {
            guard.waitUncancelable(self.io);
        }
    }

    fn resumeForeground(self: *DetachState) void {
        const buffered, const out = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            const pending = guard.value.pending_after_snapshot.toOwnedSlice(self.gpa) catch &.{};
            const output = guard.value.fg_output;
            guard.value.snapshotted = false;
            guard.value.fg_alive = true;
            break :blk .{ pending, output };
        };
        defer if (buffered.len > 0) self.gpa.free(buffered);
        if (buffered.len > 0) {
            if (out) |sink| sink.send(sink.ctx, self.call.ctx.call.call_id, buffered);
        }
    }

    fn enterForegroundTurn(self: *DetachState) ?tools.Turn {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        if (!guard.value.fg_alive) return null;
        const turn = guard.value.fg_turn orelse return null;
        guard.value.fg_active += 1;
        return turn;
    }

    fn leaveForeground(self: *DetachState) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.fg_active -= 1;
        if (guard.value.fg_active == 0) guard.broadcast(self.io);
    }

    fn finishInJob(handle: Jobs.Handle, raw: *anyopaque) Jobs.Outcome {
        const self: *DetachState = @ptrCast(@alignCast(raw));
        const buffered = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.fg_output = null;
            guard.value.fg_progress = null;
            guard.value.fg_nested = null;
            guard.value.fg_turn = null;
            guard.value.job = handle.job;
            break :blk guard.value.pending_after_snapshot.toOwnedSlice(self.gpa) catch &.{};
        };
        defer if (buffered.len > 0) self.gpa.free(buffered);
        if (buffered.len > 0) Job.sendOutput(handle.job, self.call.ctx.call.call_id, buffered);

        var wake: Io.Event = .unset;
        var done_listener: Latch.Listener = .{ .event = &wake };
        var abort_listener: Latch.Listener = .{ .event = &wake };
        self.done.listen(self.io, &done_listener);
        defer self.done.unlisten(self.io, &done_listener);
        handle.abort().listen(self.io, &abort_listener);
        defer handle.abort().unlisten(self.io, &abort_listener);

        while (!self.done.isSet()) {
            if (handle.abort().isSet()) self.abort.set(self.io);
            wake.reset();
            if (self.done.isSet()) break;
            if (handle.abort().isSet() and !self.abort.isSet()) continue;
            wake.waitUncancelable(self.io);
        }

        if (self.has_worker) {
            self.worker.await(self.io);
            self.has_worker = false;
        }
        const res = self.result orelse return .{ .status = .failed, .text = "out of memory" };
        const arena = self.call.arena.allocator();
        const tool = self.call.tool;
        const args = self.call.args_json;
        if (res.next != null or self.foreground == .staged) self.useJob(handle);
        const final = switch (self.foreground) {
            .completed, .offer => if (res.next) |state| tool.drive(self.call.ctx, arena, args, .{
                .state = state,
                .output = res.saved_output orelse "",
            }, handle) else res,
            .staged => blk: {
                self.call.useCompletionId(handle);
                const registry = self.call.registry();
                if (res.next) |state| break :blk registry.runJob(self.call.ctx, arena, tool, args, state, handle);
                const ended = staged.Ended.of(res).withoutYielded(arena) catch res;
                break :blk registry.finishJob(self.call.ctx, arena, tool, args, ended, handle);
            },
        };
        return CallState.outcome(arena, handle, &self.call.restart_point, final);
    }

    fn useJob(self: *DetachState, handle: Jobs.Handle) void {
        self.call.restart_point.cooperate = if (self.call.ctx.env.resumable) handle.cooperateHook() else null;
        self.call.ctx.call.job_id = handle.id();
        self.call.ctx.call.abort = handle.abort();
        self.call.ctx.call.stopped = null;
        self.call.ctx.call.checkpoint_wait = self.call.ctx.env.resumable;
        self.call.ctx.call.background = true;
        self.call.ctx.call.in_background = true;
    }

    fn sendOutput(raw: *anyopaque, call_id: []const u8, text: []const u8) void {
        const self: *DetachState = @ptrCast(@alignCast(raw));
        const Target = union(enum) { none, job: *Job, fg: tools.Output };
        const target: Target = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            const state = guard.value;
            if (state.job) |job| break :blk .{ .job = job };
            if (state.snapshotted) {
                // ziglint-ignore: Z026
                state.pending_after_snapshot.appendSlice(self.gpa, text) catch {};
                break :blk .none;
            }
            state.total += text.len;
            appendKept(&state.seen, self.gpa, text);
            if (!state.fg_alive) break :blk .none;
            const fg = state.fg_output orelse break :blk .none;
            state.fg_active += 1;
            break :blk .{ .fg = fg };
        };
        switch (target) {
            .none => {},
            .job => |job| Job.sendOutput(job, call_id, text),
            .fg => |output| {
                defer self.leaveForeground();
                output.send(output.ctx, call_id, text);
            },
        }
    }

    fn sendProgress(
        raw: *anyopaque,
        call_id: []const u8,
        tool_name: []const u8,
        summary: []const u8,
        text: []const u8,
    ) void {
        const self: *DetachState = @ptrCast(@alignCast(raw));
        const Target = union(enum) { none, job: *Job, fg: tools.Progress };
        const target: Target = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            const state = guard.value;
            if (state.job) |job| break :blk .{ .job = job };
            if (!state.fg_alive) break :blk .none;
            const fg = state.fg_progress orelse break :blk .none;
            state.fg_active += 1;
            break :blk .{ .fg = fg };
        };
        switch (target) {
            .none => {},
            .job => |job| Job.sendProgress(job, call_id, tool_name, summary, text),
            .fg => |progress| {
                defer self.leaveForeground();
                progress.set(progress.ctx, call_id, tool_name, summary, text);
            },
        }
    }

    const NestedTarget = union(enum) { none, job: *Job, fg: tools.Nested };

    fn enterNested(self: *DetachState) NestedTarget {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const state = guard.value;
        if (state.job) |job| return .{ .job = job };
        if (!state.fg_alive) return .none;
        const fg = state.fg_nested orelse return .none;
        state.fg_active += 1;
        return .{ .fg = fg };
    }

    fn sendNestedCall(raw: *anyopaque, call: tools.CallEvent) void {
        const self: *DetachState = @ptrCast(@alignCast(raw));
        switch (self.enterNested()) {
            .none => {},
            .job => |job| Job.sendNestedCall(job, call),
            .fg => |nested| {
                defer self.leaveForeground();
                nested.on_call(nested.ctx, call);
            },
        }
    }

    fn sendNestedStart(raw: *anyopaque, call_id: []const u8, started_ms: i64, actions: []const tools.Action) void {
        const self: *DetachState = @ptrCast(@alignCast(raw));
        switch (self.enterNested()) {
            .none => {},
            .job => |job| if (!self.call.ctx.call.hidden) Job.sendNestedStart(job, call_id, started_ms, actions),
            .fg => |nested| {
                defer self.leaveForeground();
                nested.on_start(nested.ctx, call_id, started_ms, actions);
            },
        }
    }

    fn sendNestedResult(raw: *anyopaque, result: tools.ResultEvent) void {
        const self: *DetachState = @ptrCast(@alignCast(raw));
        switch (self.enterNested()) {
            .none => {},
            .job => |job| Job.sendNestedResult(job, result),
            .fg => |nested| {
                defer self.leaveForeground();
                nested.on_result(nested.ctx, result);
            },
        }
    }

    fn setActivity(raw: *anyopaque, text: []const u8) void {
        const self: *DetachState = @ptrCast(@alignCast(raw));
        const turn = self.enterForegroundTurn() orelse return;
        defer self.leaveForeground();
        if (turn.activity) |activity| activity.set(activity.ctx, text);
    }

    fn changeCd(raw: *anyopaque, cwd: []const u8) anyerror!void {
        const self: *DetachState = @ptrCast(@alignCast(raw));
        const turn = self.enterForegroundTurn() orelse return error.Unavailable;
        defer self.leaveForeground();
        const cd = turn.cd orelse return error.Unavailable;
        return cd.change(cd.ctx, cwd);
    }

    fn appendKept(kept: *std.ArrayList(u8), gpa: Allocator, text: []const u8) void {
        if (text.len == 0) return;
        if (text.len >= max_kept) {
            kept.clearRetainingCapacity();
            // ziglint-ignore: Z026
            kept.appendSlice(gpa, text[text.len - max_kept ..]) catch {};
            return;
        }
        const over = kept.items.len + text.len -| max_kept;
        if (over > 0) {
            const remain = kept.items.len - over;
            @memmove(kept.items[0..remain], kept.items[over..]);
            kept.items.len = remain;
        }
        // ziglint-ignore: Z026
        kept.appendSlice(gpa, text) catch {};
    }
};

fn formatRestartYieldHeader(
    arena: Allocator,
    io: Io,
    job: *const Job,
    restart: *tools.Context.RestartPoint,
) ?[]const u8 {
    var where_buf: [64]u8 = undefined;
    const where = restart.where(io, &where_buf);
    var out: std.ArrayList(u8) = .empty;
    out.print(arena, "Background job #{d} ({s}", .{ job.id, job.tool }) catch return null;
    if (job.label.len > 0 and !std.mem.eql(u8, job.label, job.tool)) {
        out.print(arena, ": {s}", .{job.label}) catch return null;
    }
    if (job.call_id.len > 0) {
        out.print(arena, ", call {s}", .{job.call_id}) catch return null;
    }
    if (where.len > 0) {
        out.print(arena, ") stopped at a safe point ({s}) for restart. Restart it if still needed.", .{where}) catch
            return null;
    } else {
        out.appendSlice(arena, ") stopped at a safe point for restart. Restart it if still needed.") catch return null;
    }
    return out.items;
}

const Job = struct {
    jobs: *Jobs,
    id: u32,
    restart_point: ?*const tools.Context.RestartPoint = null,
    agent_id: []const u8,
    call_id: []const u8,
    parent_id: ?[]const u8 = null,
    script: bool = false,
    tool: []const u8,
    icon: ?[]const u8 = null,
    label: []const u8,
    progress: []const u8 = "",
    display: tools.content.Block = .{},
    progress_seq: u64 = 0,
    started: Io.Timestamp,
    last_activity: ?Io.Timestamp = null,
    started_ms: i64,
    /// Spill file metadata returned by the call, owned by the jobs allocator.
    spilled: ?tools.CallOutput.Spilled = null,
    state: *anyopaque = undefined,
    run_fn: ?*const fn (handle: Jobs.Handle, state: *anyopaque) Jobs.Outcome = null,
    deinit_fn: ?*const fn (gpa: Allocator, io: Io, state: *anyopaque) void = null,
    args_json: []const u8 = "",
    next_state: []const u8 = "",
    next_output: []const u8 = "",
    resumable: bool = false,
    /// Set once the call's last continue stage returns. `next_state` keeps the
    /// state of that step until the job ends.
    cooperating: bool = false,
    parked: bool = false,
    resume_work: Io.Event = .unset,
    steps_ended: bool = false,
    task: Io.Future(void) = undefined,
    has_task: bool = false,
    /// Set once `reserveSlot` commits so worker tasks never touch uninitialized state.
    ready: Io.Event = .unset,
    /// Set when the job is stopped or shut down.
    abort: Latch = .{},
    /// Set once `status` is populated, waking any `wait` callers.
    done: Latch = .{},
    /// Number of callers currently blocked in `wait` on this job.
    waiters: u32 = 0,
    /// The end of the output, at most `max_kept` bytes.
    kept: std.ArrayList(u8) = .empty,
    /// Every byte of output so far, also those no longer kept.
    total: u64 = 0,
    /// Where the last read ended, in the count of `total`.
    read_to: u64 = 0,
    /// Final staged result, owned by the task's state.
    completed: ?staged.Completed = null,
    /// Final result text returned by the task, owned by `jobs.gpa`.
    result_text: []const u8 = "",
    details_json: []const u8 = "",
    /// Rendered final result body for protocol snapshots, owned by `jobs.gpa`.
    end_body: tools.content.Body = &.{},
    /// True when `end_body` came from `outcome.body` rather than a plain preview.
    has_outcome_body: bool = false,
    /// Whether a read returned the result text, so later reads leave it out.
    result_returned: bool = false,
    /// Whether the agent saw the whole result, from a read or the end event.
    result_read: bool = false,
    incomplete: bool = false,
    status: ?Jobs.Status = null,
    /// How long the job ran, once it ended.
    ended: ?Io.Duration = null,
    /// Wall-clock Unix milliseconds when the job ended.
    ended_ms: ?i64 = null,
    /// True while `ended.send` is delivering this job's end event.
    notifying: bool = false,
    stopping: bool = false,
    /// Its end goes to `on_end` only, and not to `send`.
    quiet: bool = false,
    /// Whether the job's task chose its ended job to remove. Removing only
    /// settled jobs keeps two ending jobs from waiting on each other's task.
    settled: bool = false,

    fn awaitAndDeinit(self: *Job, gpa: Allocator, io: Io) void {
        if (self.has_task) self.task.await(io);
        self.deinit(gpa, io);
    }

    fn deinit(self: *Job, gpa: Allocator, io: Io) void {
        if (self.next_state.len > 0) gpa.free(self.next_state);
        if (self.next_output.len > 0) gpa.free(self.next_output);
        if (self.deinit_fn) |drop| drop(gpa, io, self.state);
        gpa.free(self.agent_id);
        gpa.free(self.call_id);
        gpa.free(self.tool);
        if (self.icon) |value| gpa.free(value);
        gpa.free(self.label);
        if (self.progress.len > 0) gpa.free(self.progress);
        self.display.deinit(gpa);
        gpa.free(self.details_json);
        if (self.result_text.len > 0) gpa.free(self.result_text);
        tools.content.deinitBody(gpa, self.end_body);
        owned.deinit(gpa, self.spilled);
        self.kept.deinit(gpa);
        gpa.destroy(self);
    }

    fn elapsedMs(self: *const Job, io: Io) u64 {
        const span = self.ended orelse self.started.untilNow(io, .awake);
        return @intCast(@divTrunc(@max(span.nanoseconds, 0), std.time.ns_per_ms));
    }

    fn sinceActivityMs(self: *const Job, io: Io) ?u64 {
        if (self.status != null) return null;
        const last = self.last_activity orelse return null;
        const span = last.untilNow(io, .awake);
        return @intCast(@divTrunc(@max(span.nanoseconds, 0), std.time.ns_per_ms));
    }

    fn summary(self: *const Job, arena: Allocator, io: Io) Allocator.Error!Jobs.Summary {
        return .{
            .id = self.id,
            .agent_id = try arena.dupe(u8, self.agent_id),
            .tool = try arena.dupe(u8, self.tool),
            .label = try arena.dupe(u8, self.label),
            .progress = try arena.dupe(u8, self.progress),
            .status = self.status,
            .elapsed_ms = self.elapsedMs(io),
            .since_activity_ms = self.sinceActivityMs(io),
        };
    }

    fn snapshotOutput(self: *const Job, arena: Allocator) Allocator.Error![]const u8 {
        return arena.dupe(u8, if (self.result_text.len > 0) self.result_text else self.kept.items);
    }

    fn readLocked(self: *Job, arena: Allocator, io: Io, mode: enum { output, wait }) Allocator.Error!Jobs.Report {
        const start = self.total - self.kept.items.len;
        const from = @max(self.read_to, start);
        const lost = from - self.read_to;
        const new = self.kept.items[from - start ..];
        var skip = new.len -| max_read;
        if (lost > 0 or skip > 0) {
            const cut = skip;
            while (skip < new.len and skip - cut < 3 and new[skip] & 0xC0 == 0x80) skip += 1;
        }
        var shown = new[skip..];
        const held = if (self.ended == null) content.partialEnd(shown) else 0;
        shown = shown[0 .. shown.len - held];
        const next_read_to = self.total - held;
        var mark_result_read = false;
        var text = try arena.dupe(u8, shown);
        var body: tools.content.Body = &.{};
        if (self.status != null and !self.result_returned and (self.result_text.len > 0 or self.has_outcome_body)) {
            mark_result_read = true;
            if (text.len == 0) text = try arena.dupe(u8, self.result_text);
            if (self.has_outcome_body) body = try tools.content.dupeBody(arena, self.end_body);
        }
        const tool_name = try arena.dupe(u8, self.tool);
        const label = try arena.dupe(u8, self.label);
        const progress = try arena.dupe(u8, self.progress);
        const file = if (self.spilled) |found|
            try owned.dupe(arena, found)
        else
            null;
        const details = if (self.status == .failed and self.details_json.len == 0)
            "job failed"
        else
            try arena.dupe(u8, self.details_json);
        const completed = if (mode == .wait) try owned.dupe(arena, self.completed) else null;
        if (completed == null or self.status != .completed) {
            self.read_to = next_read_to;
            if (mark_result_read) self.result_returned = true;
            if (self.status != null and lost + skip == 0) self.result_read = true;
        }
        return .{
            .tool = tool_name,
            .label = label,
            .progress = progress,
            .text = text,
            .omitted = lost + skip,
            .completed = completed,
            .details_json = details,
            .status = self.status,
            .incomplete = self.incomplete,
            .elapsed_ms = self.elapsedMs(io),
            .since_activity_ms = self.sinceActivityMs(io),
            .file = file,
            .body = body,
        };
    }

    /// Whether a staged call ran its last stage. A restart waits for its end.
    fn completingStaged(self: *const Job) bool {
        return self.parent_id != null and self.steps_ended;
    }

    fn hasOutput(self: *Job) bool {
        const guard = self.jobs.state.lock(self.jobs.io);
        defer guard.unlock(self.jobs.io);
        return self.kept.items.len > 0;
    }

    /// Appends `text` on a new line.
    fn appendLine(self: *Job, text: []const u8) void {
        if (text.len == 0) return;
        const ended = ended: {
            const guard = self.jobs.state.lock(self.jobs.io);
            defer guard.unlock(self.jobs.io);
            break :ended std.mem.endsWith(u8, self.kept.items, "\n");
        };
        if (!ended) self.append("\n");
        self.append(text);
    }

    fn append(self: *Job, bytes: []const u8) void {
        const jobs = self.jobs;
        var listener: ?Jobs.Ended = null;
        {
            const guard = jobs.state.lock(jobs.io);
            defer guard.unlock(jobs.io);
            self.kept.appendSlice(jobs.gpa, bytes) catch return;
            self.total += bytes.len;
            if (bytes.len > 0 and self.status == null) {
                self.last_activity = Io.Clock.awake.now(jobs.io);
            }
            if (self.kept.items.len > max_kept) {
                @memmove(self.kept.items[0..max_read], self.kept.items[self.kept.items.len - max_read ..]);
                self.kept.shrinkRetainingCapacity(max_read);
            }
            if (bytes.len > 0) {
                if (guard.value.ended) |ended| {
                    if (ended.on_output != null) {
                        guard.value.sending += 1;
                        listener = ended;
                    }
                }
            }
        }
        if (listener) |ended| {
            ended.on_output.?(ended.ctx, self.agent_id, self.id, self.call_id, bytes);
            jobs.finishSending();
        }
    }

    fn sendOutput(ctx: *anyopaque, _: []const u8, text: []const u8) void {
        const self: *Job = @ptrCast(@alignCast(ctx));
        self.append(text);
    }

    fn sendProgress(
        ctx: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: []const u8,
        text: []const u8,
    ) void {
        const self: *Job = @ptrCast(@alignCast(ctx));
        self.setProgress(text);
    }

    fn applyProgressLocked(self: *Job, clean: []const u8, refresh_on_same: bool) ?u64 {
        const jobs = self.jobs;
        if (self.status != null) return null;
        if (std.mem.eql(u8, self.progress, clean)) {
            if (refresh_on_same and clean.len > 0) {
                self.last_activity = Io.Clock.awake.now(jobs.io);
            }
            return null;
        }
        const next = if (clean.len > 0) jobs.gpa.dupe(u8, clean) catch return null else "";
        if (self.progress.len > 0) jobs.gpa.free(self.progress);
        self.progress = next;
        if (clean.len > 0) {
            self.last_activity = Io.Clock.awake.now(jobs.io);
        }
        self.display.deinit(jobs.gpa);
        self.display = .{};
        self.progress_seq +%= 1;
        return self.progress_seq;
    }

    fn setProgress(self: *Job, raw: []const u8) void {
        const clean = std.mem.trim(u8, std.mem.sliceTo(raw, '\n'), " \t\r");
        const jobs = self.jobs;
        var listener: ?Jobs.Ended = null;
        var seq: u64 = 0;
        var label_copy: []const u8 = "";
        var progress_copy: []const u8 = "";
        {
            const guard = jobs.state.lock(jobs.io);
            defer guard.unlock(jobs.io);
            seq = self.applyProgressLocked(clean, true) orelse return;
            if (guard.value.ended) |ended| {
                if (ended.on_progress != null) {
                    label_copy = jobs.gpa.dupe(u8, self.label) catch "";
                    progress_copy = if (self.progress.len > 0) jobs.gpa.dupe(u8, self.progress) catch "" else "";
                    guard.value.sending += 1;
                    listener = ended;
                }
            }
        }
        defer {
            if (label_copy.len > 0) jobs.gpa.free(label_copy);
            if (progress_copy.len > 0) jobs.gpa.free(progress_copy);
        }
        if (listener) |ended| {
            ended.on_progress.?(
                ended.ctx,
                self.agent_id,
                self.id,
                seq,
                self.call_id,
                self.tool,
                label_copy,
                progress_copy,
            );
            jobs.finishSending();
        }
    }

    const ActiveNested = struct { ctx: *anyopaque, cb: Jobs.NestedCallbacks };

    fn acquireNested(self: *Job) ?ActiveNested {
        const jobs = self.jobs;
        const guard = jobs.state.lock(jobs.io);
        defer guard.unlock(jobs.io);
        const ended = guard.value.ended orelse return null;
        const cb = ended.nested orelse return null;
        guard.value.sending += 1;
        return .{ .ctx = ended.ctx, .cb = cb };
    }

    fn sendNestedCall(ctx: *anyopaque, call: tools.CallEvent) void {
        const self: *Job = @ptrCast(@alignCast(ctx));
        const active = self.acquireNested() orelse return;
        defer self.jobs.finishSending();
        active.cb.on_call(active.ctx, self.agent_id, call);
    }

    fn sendNestedStart(
        ctx: *anyopaque,
        call_id: []const u8,
        started_ms: i64,
        call_actions: []const tools.Action,
    ) void {
        const self: *Job = @ptrCast(@alignCast(ctx));
        const active = self.acquireNested() orelse return;
        defer self.jobs.finishSending();
        active.cb.on_start(active.ctx, self.agent_id, call_id, started_ms, call_actions);
    }

    fn sendNestedResult(ctx: *anyopaque, result: tools.ResultEvent) void {
        const self: *Job = @ptrCast(@alignCast(ctx));
        const active = self.acquireNested() orelse return;
        defer self.jobs.finishSending();
        active.cb.on_result(active.ctx, self.agent_id, result);
    }

    fn registerWait(raw: *anyopaque) *const Latch {
        const self: *Job = @ptrCast(@alignCast(raw));
        const jobs = self.jobs;
        while (true) {
            {
                const guard = jobs.state.lock(jobs.io);
                defer guard.unlock(jobs.io);
                if (!jobs.preparation.isSet() or self.next_state.len == 0 or self.stopping or self.cooperating) {
                    self.cooperating = true;
                    return &jobs.preparation;
                }
                self.park();
            }
            self.resume_work.waitUncancelable(jobs.io);
        }
    }

    fn park(self: *Job) void {
        self.resume_work.reset();
        self.parked = true;
    }

    fn runTask(self: *Job) void {
        self.ready.waitUncancelable(self.jobs.io);
        const run_fn = self.run_fn.?;
        self.finish(run_fn(.{ .job = self }, self.state));
    }

    fn finish(self: *Job, outcome: Jobs.Outcome) void {
        const jobs = self.jobs;
        const io = jobs.io;
        const details = jobs.gpa.dupe(u8, outcome.details_json) catch "";
        const copy_failed = details.len != outcome.details_json.len;
        const owned_text = if (copy_failed) "" else jobs.gpa.dupe(u8, outcome.text) catch "";
        const spilled = if (outcome.spilled) |file| owned.dupe(jobs.gpa, file) catch null else null;
        var event_arena: std.heap.ArenaAllocator = .init(jobs.gpa);
        defer event_arena.deinit();
        var listener: ?Jobs.Ended = null;
        var seconds: f64 = 0;
        var final_status: Jobs.Status = undefined;
        var ended_ms: i64 = 0;
        var preview: EventText = .{ .text = owned_text };
        var short_preview: []const u8 = "";
        var quiet = false;
        {
            const guard = jobs.state.lock(io);
            defer guard.unlock(io);
            if (owned_text.len == 0 and self.kept.items.len > 0) {
                const tail = tailPreview(self.kept.items, self.total);
                preview = .{
                    .text = event_arena.allocator().dupe(u8, tail.text) catch "",
                    .cut = tail.cut,
                };
            }
            short_preview = previewSlice(preview);
            if (!copy_failed and outcome.body.len > 0) {
                self.end_body = tools.content.dupeBody(jobs.gpa, outcome.body) catch &.{};
                self.has_outcome_body = self.end_body.len > 0;
            } else if (short_preview.len > 0) {
                if (tools.content.plainBody(event_arena.allocator(), short_preview)) |plain_body| {
                    self.end_body = tools.content.dupeBody(jobs.gpa, plain_body) catch &.{};
                } else |_| {}
            }
            listener = guard.value.ended;
            quiet = self.quiet;
            if (listener != null) {
                guard.value.sending += 1;
                self.notifying = !quiet;
            }
            self.ended = self.started.untilNow(io, .awake);
            ended_ms = Io.Clock.real.now(io).toMilliseconds();
            self.ended_ms = ended_ms;
            self.details_json = details;
            final_status = if (self.stopping) .stopped else if (copy_failed) .failed else outcome.status;
            if (self.cooperating and final_status != .completed) {
                if (self.next_state.len != 0) jobs.gpa.free(self.next_state);
                if (self.next_output.len != 0) jobs.gpa.free(self.next_output);
                self.next_state = "";
                self.next_output = "";
                if (jobs.preparation.isSet() and !self.stopping) guard.value.preparation_failed = true;
            }
            self.status = final_status;
            if (self.progress.len > 0) {
                jobs.gpa.free(self.progress);
                self.progress = "";
            }
            self.display.deinit(jobs.gpa);
            self.display = .{};
            self.progress_seq +%= 1;
            self.incomplete = outcome.incomplete;
            self.completed = outcome.completed;
            self.result_text = owned_text;
            self.spilled = spilled;
            self.result_read = listener != null and !quiet and preview.cut == .none and
                std.mem.trim(u8, preview.text, &std.ascii.whitespace).len <= max_event_result;
            self.done.set(io);
            seconds = @as(f64, @floatFromInt(self.ended.?.nanoseconds)) / std.time.ns_per_s;
        }
        const ended = listener orelse return self.evict();
        if (ended.on_end) |notify_end| {
            notify_end(ended.ctx, self.id, final_status, self.end_body, ended_ms);
        }
        const text = formatEvent(
            event_arena.allocator(),
            self.id,
            self.tool,
            final_status,
            seconds,
            preview,
            outcome.incomplete,
            outcome.event_header,
        );
        if (!quiet) ended.send(ended.ctx, self.agent_id, self.tool, self.id, text, self.end_body);
        {
            const guard = jobs.state.lock(io);
            defer guard.unlock(io);
            if (!ended.ack_on_deliver) self.notifying = false;
            guard.value.sending -= 1;
            if (guard.value.sending == 0) guard.broadcast(io);
        }
        self.evict();
    }

    /// Evicts excess ended jobs for this job's agent, then marks this job settled.
    fn evict(self: *Job) void {
        self.jobs.evictAgent(self.agent_id, self);
    }
};

fn snapshotCall(target: *CallState, ctx: tools.Context, args_json: []const u8) Allocator.Error!void {
    const arena = target.arena.allocator();
    target.args_json = try arena.dupe(u8, args_json);
    target.ctx = try ctx.snapshot(arena);
}

const EventText = struct {
    text: []const u8 = "",
    cut: Cut = .none,

    const Cut = enum { none, head, tail };
};

fn tailPreview(kept: []const u8, total: u64) EventText {
    const trimmed = std.mem.trim(u8, kept, &std.ascii.whitespace);
    if (trimmed.len == 0) return .{};
    const dropped = total > kept.len;
    if (!dropped and trimmed.len <= max_event_result) {
        return .{ .text = trimmed, .cut = .none };
    }
    var start = trimmed.len -| max_event_result;
    const utf8_start = start;
    while (start < trimmed.len and start - utf8_start < 3 and trimmed[start] & 0xC0 == 0x80) {
        start += 1;
    }
    const at_line_start = start > 0 and trimmed[start - 1] == '\n';
    if (!at_line_start) {
        if (std.mem.findScalarPos(u8, trimmed, start, '\n')) |nl| {
            if (nl + 1 < trimmed.len) start = nl + 1;
        }
    }
    return .{ .text = trimmed[start..], .cut = .head };
}

fn previewSlice(preview: EventText) []const u8 {
    if (preview.cut == .head) return preview.text;
    const trimmed = std.mem.trim(u8, preview.text, &std.ascii.whitespace);
    if (trimmed.len == 0) return "";
    if (preview.cut == .none and trimmed.len <= max_event_result) return trimmed;
    return trimmed[0..content.cut(trimmed, max_event_result)];
}

fn formatEvent(
    arena: Allocator,
    id: u32,
    tool: []const u8,
    status: Jobs.Status,
    seconds: f64,
    preview: EventText,
    incomplete: bool,
    event_header: ?[]const u8,
) []const u8 {
    var header_buf: [256]u8 = undefined;
    const header = event_header orelse blk: {
        const verb = switch (status) {
            .completed => "completed",
            .failed => "failed",
            .stopped => "was stopped",
        };
        break :blk std.mem.print(
            &header_buf,
            "job {d} ({s}) {s} after {d:.1}s{s}",
            .{ id, tool, verb, seconds, if (incomplete) Jobs.incomplete_note else "" },
        ) catch "job ended";
    };
    if (preview.cut == .head) {
        if (preview.text.len == 0) return arena.dupe(u8, header) catch "";
        return arena.print(
            "{s}\n\n[earlier output omitted; use job__output to read more]\n\n{s}",
            .{ header, preview.text },
        ) catch "";
    }
    const trimmed = std.mem.trim(u8, preview.text, &std.ascii.whitespace);
    if (trimmed.len == 0) return arena.dupe(u8, header) catch "";
    if (preview.cut == .none and trimmed.len <= max_event_result) {
        return arena.print("{s}\n\n{s}", .{ header, trimmed }) catch "";
    }
    const cut = content.cut(trimmed, max_event_result);
    return arena.print(
        "{s}\n\n{s}\n\n[output truncated; use job__output to read the rest]",
        .{ header, trimmed[0..cut] },
    ) catch "";
}

test "a job fails when it cannot retain structured results" {
    const testing = std.testing;
    var buffer: [0]u8 = .{};
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var jobs: Jobs = .init(fixed.allocator(), testing.io);
    defer jobs.deinit();
    var job: Job = .{
        .jobs = &jobs,
        .id = 1,
        .agent_id = "",
        .call_id = "",
        .tool = "tool",
        .label = "",
        .started = Io.Clock.awake.now(testing.io),
        .started_ms = 0,
    };
    job.finish(.{ .status = .completed, .details_json = "false" });
    try testing.expectEqual(Jobs.Status.failed, job.status.?);
    try testing.expectEqualStrings("", job.details_json);
}

test "job output compacts without losing readable bytes or changing the omitted count" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    var job: Job = .{
        .jobs = &jobs,
        .id = 1,
        .agent_id = "",
        .call_id = "",
        .tool = "bash",
        .label = "",
        .started = Io.Clock.awake.now(testing.io),
        .started_ms = 0,
    };
    defer job.kept.deinit(testing.allocator);
    try jobs.state.inner.entries.put(testing.allocator, 1, &job);
    defer jobs.state.inner.entries.deinit(testing.allocator);

    for ("abcde") |byte| {
        var chunk: [max_read / 2]u8 = @splat(byte);
        job.append(&chunk);
    }
    try testing.expect(job.kept.items.len <= 2 * max_read);
    const first = (try jobs.read(arena.allocator(), "", 1)).?;
    try testing.expectEqual(3 * max_read / 2, first.omitted);
    try testing.expectEqual(max_read, first.text.len);
    try testing.expect(std.mem.allEqual(u8, first.text[0 .. max_read / 2], 'd'));
    try testing.expect(std.mem.allEqual(u8, first.text[max_read / 2 ..], 'e'));

    job.append("next");
    const second = (try jobs.read(arena.allocator(), "", 1)).?;
    try testing.expectEqual(0, second.omitted);
    try testing.expectEqualStrings("next", second.text);

    var chunk: [max_read - 2]u8 = @splat('f');
    job.append("\u{20AC}");
    job.append(&chunk);
    const third = (try jobs.read(arena.allocator(), "", 1)).?;
    try testing.expectEqual(3, third.omitted);
    try testing.expectEqualSlices(u8, &chunk, third.text);

    job.append("a\xe2\x82");
    const head = (try jobs.read(arena.allocator(), "", 1)).?;
    try testing.expectEqual(0, head.omitted);
    try testing.expectEqualStrings("a", head.text);
    job.append("\xac");
    try testing.expectEqualStrings("\u{20AC}", (try jobs.read(arena.allocator(), "", 1)).?.text);
    job.append("\xe2");
    job.ended = .zero;
    try testing.expectEqualStrings("\xe2", (try jobs.read(arena.allocator(), "", 1)).?.text);
}

test "only an explicit background flag launches a single-stage call" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;
    const Stub = struct {
        gate: Io.Event = .unset,

        const Self = @This();

        fn run(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            ctx.show("streamed\n");
            self.gate.waitUncancelable(ctx.env.io);
            if (ctx.call.abort.isSet()) return tools.plainResult(arena, "cancelled", true);
            var result = tools.plainResult(arena, arena.print("args={s}", .{args_json}) catch "", false);
            result.rest = result.text;
            return result;
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stub: Stub = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "slow",
        .description = "Slow tool.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\"}}}",
        .ctx = &stub,
        .execute = Stub.run,
    });
    try builder.register(.{
        .name = "always_bg",
        .description = "Background by default.",
        .parameters_json = "{\"type\":\"object\",\"properties\":" ++
            "{\"background\":{\"type\":\"boolean\",\"default\":true,\"visibility\":\"lua\"}}}",
        .ctx = &stub,
        .execute = Stub.run,
    });
    const reg = builder.registry();

    const defs = try reg.definitions(arena);
    try testing.expectEqual(tools.Visibility.lua, defs.get("job__wait").?.visibility);
    try testing.expectEqual(tools.Visibility.both, defs.get("job__status").?.visibility);
    try testing.expectEqual(tools.Visibility.both, defs.get("job__output").?.visibility);
    try testing.expectEqual(tools.Visibility.both, defs.get("job__stop").?.visibility);

    const without = [_][]const u8{
        "write",
        "edit",
        "job__status",
        "job__output",
        "job__wait",
        "job__stop",
        "cd",
        "always_bg",
    };
    for (without) |name| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, defs.get(name).?.parameters_json, .{});
        if (parsed.object.get("properties")) |props| {
            try testing.expect(!props.object.contains("background"));
        }
    }
    for ([_][]const u8{ "bash", "read", "slow" }) |name| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, defs.get(name).?.parameters_json, .{});
        const bg = parsed.object.get("properties").?.object.get("background").?;
        try testing.expectEqualStrings("boolean", bg.object.get("type").?.string);
    }

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{
            .io = testing.io,
            .gpa = testing.allocator,
            .environ = .empty,
            .metadata = .{ .agent_id = "agent-a" },
        },
        .call = .{ .abort = &abort },
        .runtime = .{ .direct_jobs = &jobs },
    };

    stub.gate.set(testing.io);
    const fg = reg.call(ctx, arena, "slow", "{\"x\":\"ok\",\"background\":false}");
    try testing.expect(!fg.is_error);
    try testing.expectEqualStrings("args={\"x\":\"ok\"}", fg.text);

    stub.gate.reset();
    defer stub.gate.set(testing.io);
    const started = reg.call(ctx, arena, "slow", "{\"x\":\"bg\",\"background\":true}");
    try testing.expect(!started.is_error);
    try testing.expect(std.mem.find(u8, started.text, "job 1") != null);

    try testing.expectEqual(0, (try jobs.continuing(arena, "agent-a")).len);

    var other_ctx = ctx;
    other_ctx.env.metadata.agent_id = "agent-b";
    try testing.expect(reg.call(other_ctx, arena, "job__output", "{\"id\":1}").is_error);
    try testing.expect(reg.call(other_ctx, arena, "job__status", "{\"id\":1}").is_error);
    try testing.expect(reg.call(other_ctx, arena, "job__stop", "{\"id\":1}").is_error);
    try testing.expectEqualStrings(
        "no background jobs",
        reg.call(other_ctx, arena, "job__status", "{}").text,
    );

    stub.gate.set(testing.io);
    const waited = reg.call(ctx, arena, "job__wait", "{\"id\":1,\"timeout\":5}");
    try testing.expect(!waited.is_error);
    try testing.expect(std.mem.find(u8, waited.text, "streamed") != null);
    try testing.expect(std.mem.find(u8, waited.text, "args={\"x\":\"bg\"}") != null);
    try testing.expect(std.mem.find(u8, waited.text, "completed") != null);

    const final = try std.json.parseFromSliceLeaky(std.json.Value, arena, waited.details_json, .{});
    try testing.expectEqualStrings("args={\"x\":\"bg\"}", final.object.get("result").?.string);

    const listed = reg.call(ctx, arena, "job__status", "{}");
    try testing.expect(!listed.is_error);
    try testing.expect(std.mem.find(u8, listed.text, "job 1") != null);
    try testing.expectEqualStrings("1 completed", try tools.content.plain(arena, listed.summary));
    try testing.expectEqual(tools.content.Role.muted, listed.summary[0].style.role);
    try testing.expectStringStartsWith(
        listed.body[0].bundle.markdown().?,
        "| Job | Tool | Status | Elapsed | Detail |",
    );

    const empty_list = reg.call(other_ctx, arena, "job__status", "{}");
    try testing.expectEqualStrings("no jobs", try tools.content.plain(arena, empty_list.summary));
    try testing.expectEqual(tools.content.Role.muted, empty_list.summary[0].style.role);
    try testing.expectEqualStrings("No background jobs.", empty_list.body[0].bundle.markdown().?);

    const omitted = reg.call(ctx, arena, "always_bg", "{}");
    try testing.expectEqualStrings("args={}", omitted.text);
    const auto_bg = reg.call(ctx, arena, "always_bg", "{\"background\":true}");
    try testing.expect(!auto_bg.is_error);
    try testing.expect(std.mem.find(u8, auto_bg.text, "job 2") != null);
    const auto_wait = reg.call(ctx, arena, "job__wait", "{\"id\":2,\"timeout\":5}");
    try testing.expect(!auto_wait.is_error);
    try testing.expect(std.mem.find(u8, auto_wait.text, "args={}") != null);

    const auto_fg = reg.call(ctx, arena, "always_bg", "{\"background\":false}");
    try testing.expect(!auto_fg.is_error);
    try testing.expectEqualStrings("args={}", auto_fg.text);

    const refused = reg.call(ctx, arena, "write", "{\"path\":\"x\",\"content\":\"\",\"background\":true}");
    try testing.expect(refused.is_error);
    try testing.expectEqualStrings("write cannot run in the background", refused.text);
}

test "a tool with background = false keeps its own background parameter" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;
    const Echo = struct {
        fn run(_: *const tools.Tool, _: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            return tools.plainResult(arena, arena.print("args={s}", .{args_json}) catch "", false);
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "render_img",
        .description = "Draws an image.",
        .parameters_json = "{\"type\":\"object\",\"properties\":" ++
            "{\"background\":{\"type\":\"string\",\"description\":\"fill\"}}}",
        .background = false,
        .execute = Echo.run,
    });
    try builder.register(.{
        .name = "cutout",
        .description = "Removes background.",
        .parameters_json = "{\"type\":\"object\",\"properties\":" ++
            "{\"background\":{\"type\":\"boolean\",\"description\":\"keep\"}}}",
        .background = false,
        .execute = Echo.run,
    });
    const reg = builder.registry();

    const defs = try reg.definitions(arena);
    const img_schema = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        defs.get("render_img").?.parameters_json,
        .{},
    );
    try testing.expectEqualStrings(
        "string",
        img_schema.object.get("properties").?.object.get("background").?.object.get("type").?.string,
    );

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{
            .io = testing.io,
            .gpa = testing.allocator,
            .environ = .empty,
            .metadata = .{ .agent_id = "agent-a" },
        },
        .call = .{ .abort = &abort },
        .runtime = .{ .direct_jobs = &jobs },
    };

    // String background parameter passes through unchanged in the foreground.
    const img_res = reg.call(ctx, arena, "render_img", "{\"background\":\"blue\"}");
    try testing.expect(!img_res.is_error);
    try testing.expectEqualStrings("args={\"background\":\"blue\"}", img_res.text);

    // Boolean background parameter passes through unchanged in the foreground without starting a job.
    const cutout_res = reg.call(ctx, arena, "cutout", "{\"background\":true}");
    try testing.expect(!cutout_res.is_error);
    try testing.expectEqualStrings("args={\"background\":true}", cutout_res.text);
    try testing.expectEqualStrings(
        "no background jobs",
        reg.call(ctx, arena, "job__status", "{}").text,
    );
}

test "a wait on a running job times out and job__stop ends it" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;
    const Hold = struct {
        fn run(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            var wake: Io.Event = .unset;
            var on_abort: Latch.Listener = .{ .event = &wake };
            ctx.call.abort.listen(ctx.env.io, &on_abort);
            defer ctx.call.abort.unlisten(ctx.env.io, &on_abort);
            if (!ctx.call.abort.isSet()) wake.waitUncancelable(ctx.env.io);
            return tools.plainResult(arena, "stopped", true);
        }
    };

    const Failure = struct {
        fn run(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            return tools.plainResult(arena, "invalid region", true);
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "hold",
        .description = "Hold.",
        .parameters_json = "{}",
        .execute = Hold.run,
    });
    try builder.register(.{
        .name = "fail",
        .description = "Fail.",
        .parameters_json = "{}",
        .execute = Failure.run,
    });
    const reg = builder.registry();

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{
            .io = testing.io,
            .gpa = testing.allocator,
            .environ = .empty,
            .metadata = .{ .agent_id = "s" },
        },
        .call = .{ .abort = &abort },
        .runtime = .{ .direct_jobs = &jobs },
    };

    try testing.expect(!reg.call(ctx, arena, "hold", "{\"background\":true}").is_error);
    const pending = reg.call(ctx, arena, "job__status", "{\"id\":1}");
    const pending_json = try std.json.parseFromSliceLeaky(std.json.Value, arena, pending.details_json, .{});
    try testing.expectEqual(@as(i64, 1), pending_json.object.get("job").?.integer);
    try testing.expectEqualStrings("running", pending_json.object.get("status").?.string);
    try testing.expectEqualStrings("hold", pending_json.object.get("tool").?.string);
    try testing.expect(pending_json.object.get("elapsed") != null);
    const timed = (try jobs.wait(arena, "s", 1, 20, &abort, null)).?;
    try testing.expect(timed.timed_out);
    try testing.expect(timed.report.status == null);

    try testing.expect(!reg.call(ctx, arena, "job__stop", "{\"id\":1}").is_error);
    const stopped = reg.call(ctx, arena, "job__wait", "{\"id\":1,\"timeout\":5}");
    try testing.expect(!stopped.is_error);
    try testing.expect(std.mem.find(u8, stopped.text, "was stopped") != null);
    try testing.expectEqualStrings("job 1 is not running", reg.call(ctx, arena, "job__stop", "{\"id\":1}").text);
    const stopped_data = try std.json.parseFromSliceLeaky(std.json.Value, arena, stopped.details_json, .{});
    try testing.expectEqualStrings("stopped", stopped_data.object.get("status").?.string);
    try testing.expect(!stopped_data.object.contains("result"));
    try testing.expect(!reg.call(ctx, arena, "fail", "{\"background\":true}").is_error);
    for (0..2) |_| {
        const rejected = reg.call(ctx, arena, "job__wait", "{\"id\":2,\"timeout\":5}");
        const failure = try std.json.parseFromSliceLeaky(std.json.Value, arena, rejected.details_json, .{});
        try testing.expectEqualStrings("failed", failure.object.get("status").?.string);
        try testing.expectEqualStrings("invalid region", failure.object.get("error").?.string);
        try testing.expect(!failure.object.contains("result"));
    }
}

test "an agent keeps at most max_ended_jobs ended jobs and removes read ones first" {
    const testing = std.testing;
    const Spec = struct {
        text: []const u8 = "",
        release: ?*Io.Event = null,

        const Self = @This();

        fn run(handle: Jobs.Handle, raw: *anyopaque) Jobs.Outcome {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (self.release) |release| release.waitUncancelable(handle.io());
            return .{ .status = .completed, .text = self.text };
        }

        fn deinit(_: Allocator, _: Io, _: *anyopaque) void {}
    };
    const Seen = struct {
        io: Io,
        mutex: Io.Mutex = .init,
        changed: Io.Condition = .init,
        ended: u32 = 0,
        removed: std.ArrayList(u32) = .empty,

        const Self = @This();

        fn send(raw: *anyopaque, _: []const u8, _: []const u8, _: u32, _: []const u8, _: tools.content.Body) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.ended += 1;
            self.changed.broadcast(self.io);
        }

        fn remove(raw: *anyopaque, id: u32) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.removed.append(testing.allocator, id) catch @panic("OOM");
            self.changed.broadcast(self.io);
        }

        fn waitFor(self: *Self, ended: u32, removed: usize) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            while (self.ended < ended or self.removed.items.len < removed) {
                self.changed.waitUncancelable(self.io, &self.mutex);
            }
        }
    };

    var seen: Seen = .{ .io = testing.io };
    defer seen.removed.deinit(testing.allocator);
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    jobs.listen(.{ .ctx = &seen, .send = Seen.send, .on_remove = Seen.remove });
    var release: Io.Event = .unset;
    defer release.set(testing.io);

    const long_text: [max_event_result + 1]u8 = @splat('x');
    var long: Spec = .{ .text = &long_text };
    var short: Spec = .{ .text = "ok" };
    var blocked: Spec = .{ .release = &release };
    const Start = struct {
        fn task(io: Io, spec: *Spec) Jobs.Task {
            return .{
                .tool = "t",
                .label = "t",
                .started = Io.Clock.awake.now(io),
                .state = spec,
                .run = Spec.run,
                .deinit = Spec.deinit,
            };
        }
    };

    for (1..max_ended_jobs + 1) |id| {
        const spec = if (id == 2) &short else &long;
        try testing.expectEqual(id, try jobs.startTask("a", Start.task(testing.io, spec)));
        seen.waitFor(@intCast(id), 0);
    }
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    _ = (try jobs.read(arena_state.allocator(), "a", 5)).?;

    _ = try jobs.startTask("a", Start.task(testing.io, &long));
    seen.waitFor(max_ended_jobs + 1, 1);
    _ = try jobs.startTask("a", Start.task(testing.io, &long));
    seen.waitFor(max_ended_jobs + 2, 2);
    _ = try jobs.startTask("a", Start.task(testing.io, &long));
    seen.waitFor(max_ended_jobs + 3, 3);
    try testing.expectEqualSlices(u32, &.{ 2, 5, 1 }, seen.removed.items);

    var last: u32 = 0;
    for (0..100) |_| last = try jobs.startTask("a", Start.task(testing.io, &blocked));
    try testing.expectEqual(100, jobs.runningFor("a"));
    _ = try jobs.startTask("a", Start.task(testing.io, &long));
    seen.waitFor(max_ended_jobs + 4, 4);
    try testing.expectEqual(3, seen.removed.items[3]);
    try testing.expectEqual(100, jobs.runningFor("a"));
    try testing.expect((try jobs.statusOf(arena_state.allocator(), "a", last)) != null);
}

test "a job can be removed as soon as the last wait on it ends" {
    const testing = std.testing;
    const Owner = struct {
        jobs: *Jobs,
        release: Io.Event = .unset,
        settled: bool = false,
        removed: bool = false,

        const Self = @This();

        fn run(handle: Jobs.Handle, raw: *anyopaque) Jobs.Outcome {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.release.waitUncancelable(handle.io());
            return .{ .status = .completed, .text = "ok" };
        }

        fn deinit(_: Allocator, _: Io, _: *anyopaque) void {}

        fn send(_: *anyopaque, _: []const u8, _: []const u8, _: u32, _: []const u8, _: tools.content.Body) void {}

        /// Ends the job and holds the wait until the job is settled.
        fn endJob(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            const io = self.jobs.io;
            self.release.set(io);
            for (0..10_000) |_| {
                {
                    const guard = self.jobs.state.lock(io);
                    defer guard.unlock(io);
                    if (guard.value.entries.values()[0].settled) self.settled = true;
                }
                if (self.settled) break;
                io.sleep(.fromMilliseconds(1), .awake) catch return;
            }
            _ = self.jobs.hasBusy("a");
        }

        fn remove(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.removed = self.jobs.tryRemoveFor("a");
        }
    };
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var owner: Owner = .{ .jobs = &jobs };
    defer owner.release.set(testing.io);
    jobs.listen(.{ .ctx = &owner, .send = Owner.send, .on_settle = Owner.remove });
    const id = try jobs.startTask("a", .{
        .tool = "t",
        .label = "t",
        .started = Io.Clock.awake.now(testing.io),
        .state = &owner,
        .run = Owner.run,
        .deinit = Owner.deinit,
    });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var abort: Latch = .{};
    var pending: Latch = .{};
    var restart: tools.Context.RestartPoint = .{
        .pending = &pending,
        .on_safe_wait = .{ .ctx = &owner, .notify = Owner.endJob },
    };
    const waited = (try jobs.wait(arena_state.allocator(), "a", id, 5000, &abort, &restart)).?;
    try testing.expect(owner.settled);
    try testing.expect(owner.removed);
    try testing.expectEqual(.completed, waited.report.status.?);
}

test "tailPreview keeps the end of kept output on UTF-8 and line boundaries" {
    const testing = std.testing;
    // Short output with nothing dropped stays uncut.
    const short = tailPreview("  alpha\nbeta\n", 13);
    try testing.expectEqual(EventText.Cut.none, short.cut);
    try testing.expectEqualStrings("alpha\nbeta", short.text);

    // When earlier output was dropped from kept, starts at the next full line.
    const dropped = tailPreview("partial\n  indented\nlast\n", 100);
    try testing.expectEqual(EventText.Cut.head, dropped.cut);
    try testing.expectEqualStrings("  indented\nlast", dropped.text);

    // Single long line with multi-byte UTF-8 skips continuation bytes cleanly.
    var utf8_line: [max_event_result + 10]u8 = undefined;
    var pos: usize = 0;
    while (pos + 2 <= utf8_line.len) : (pos += 2) {
        utf8_line[pos] = 0xC3;
        utf8_line[pos + 1] = 0xA9; // 'é'
    }
    const long_utf8 = tailPreview(utf8_line[0..pos], pos);
    try testing.expectEqual(EventText.Cut.head, long_utf8.cut);
    try testing.expect(long_utf8.text.len <= max_event_result);
    try testing.expect(std.unicode.utf8ValidateSlice(long_utf8.text));
}

test "job output and wait forward the underlying tool's rich MIME body" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const MarkdownTool = struct {
        fn exec(_: *const tools.Tool, _: tools.Context, a: Allocator, _: []const u8) tools.Result {
            return .{
                .text = "**bold** reply",
                .body = tools.content.markdownBody(a, "**bold** reply") catch &.{},
            };
        }
        const tool: tools.Tool = .{
            .name = "md",
            .description = "returns markdown",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .execute = exec,
        };
    };

    const DiffTool = struct {
        fn exec(_: *const tools.Tool, _: tools.Context, a: Allocator, _: []const u8) tools.Result {
            const part = tools.content.diffPart(a, "-old\n+new\n") catch
                return tools.plainResult(a, "-old\n+new\n", false);
            return .{
                .text = "-old\n+new\n",
                .body = a.dupe(tools.content.Part, &.{part}) catch &.{},
            };
        }
        const tool: tools.Tool = .{
            .name = "patch",
            .description = "returns diff",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .execute = exec,
        };
    };

    var builder: Registry.Builder = try .init(arena);
    try builder.register(MarkdownTool.tool);
    try builder.register(DiffTool.tool);
    const reg = builder.registry();

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{
            .io = testing.io,
            .gpa = testing.allocator,
            .environ = .empty,
            .metadata = .{ .agent_id = "s" },
        },
        .call = .{ .abort = &abort },
        .runtime = .{ .direct_jobs = &jobs },
    };

    try testing.expect(!reg.call(ctx, arena, "md", "{\"background\":true}").is_error);
    try testing.expect(!reg.call(ctx, arena, "patch", "{\"background\":true}").is_error);

    // Wait for job 1 so action=output reads a completed job.
    for (0..200) |_| {
        const info = (try jobs.statusOf(arena, "s", 1)).?;
        if (info.status != null) break;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }

    const out = reg.call(ctx, arena, "job__output", "{\"id\":1}");
    try testing.expect(!out.is_error);
    try testing.expectEqual(@as(usize, 1), out.body.len);
    try testing.expectEqualStrings("**bold** reply", out.body[0].bundle.markdown().?);

    // Journal replay via details_json preserves the rich body too.
    const parsed = try std.json.parseFromSliceLeaky(
        output_tool.Data,
        arena,
        out.details_json,
        .{ .ignore_unknown_fields = true },
    );
    const replayed = try output_tool.renderResult(arena, out.text, parsed);
    try testing.expectEqual(@as(usize, 1), replayed.body.len);
    try testing.expectEqualStrings("**bold** reply", replayed.body[0].bundle.markdown().?);

    // A second output read after the result was already consumed does not repeat the body.
    const again = reg.call(ctx, arena, "job__output", "{\"id\":1}");
    try testing.expect(!again.is_error);
    try testing.expectEqual(@as(usize, 1), again.body.len);
    const again_md = again.body[0].bundle.markdown().?;
    try testing.expectStringStartsWith(again_md, "**Job 1** `md`");
    try testing.expect(std.mem.find(u8, again_md, "**bold** reply") == null);

    // action=wait on job 2 also preserves its diff MIME body.
    const waited = reg.call(ctx, arena, "job__wait", "{\"id\":2,\"timeout\":5}");
    try testing.expect(!waited.is_error);
    try testing.expectEqual(@as(usize, 1), waited.body.len);
    try testing.expectEqualStrings("-old\n+new\n", waited.body[0].bundle.diff().?);
}

test "a progress update frees its copies when memory runs out" {
    const testing = std.testing;
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var done: Io.Event = .unset;
    defer done.set(testing.io);
    const Runner = struct {
        fn run(handle: Jobs.Handle, raw: *anyopaque) Jobs.Outcome {
            const event: *Io.Event = @ptrCast(@alignCast(raw));
            event.waitUncancelable(handle.io());
            return .{ .status = .completed };
        }

        fn noopDeinit(_: Allocator, _: Io, _: *anyopaque) void {}

        fn update(gpa: Allocator, running: *Jobs, id: u32) !void {
            running.setProgress(id, "");
            const updated = (try running.updateProgress(gpa, id, "step 1")).updated;
            defer updated.deinit(gpa);
            try testing.expectEqualStrings("a1", updated.agent);
            try testing.expectEqualStrings("step 1", updated.text);
        }
    };
    const id = try jobs.startTask("a1", .{
        .call_id = "c1",
        .tool = "worker",
        .label = "run task",
        .started = Io.Clock.awake.now(testing.io),
        .state = &done,
        .run = Runner.run,
        .deinit = Runner.noopDeinit,
    });
    try testing.checkAllAllocationFailures(testing.allocator, Runner.update, .{ &jobs, id });
}

test "job progress updates Snapshot, Summary, and display with monotonic seq guard, and clears on finish" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Watcher = struct {
        last_seq: u64 = 0,
        last_text: std.ArrayList(u8) = .empty,
        calls: usize = 0,
        gpa: Allocator,

        const Self = @This();

        fn deinit(self: *Self) void {
            self.last_text.deinit(self.gpa);
            self.* = undefined;
        }

        fn noop(
            _: *anyopaque,
            _: []const u8,
            _: []const u8,
            _: u32,
            _: []const u8,
            _: []const tools.content.Part,
        ) void {}

        fn onProgress(
            raw: *anyopaque,
            _: []const u8,
            _: u32,
            seq: u64,
            _: []const u8,
            _: []const u8,
            _: []const u8,
            progress: []const u8,
        ) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.last_seq = seq;
            self.calls += 1;
            self.last_text.clearRetainingCapacity();
            self.last_text.appendSlice(self.gpa, progress) catch return;
        }
    };

    var watcher: Watcher = .{ .gpa = testing.allocator };
    defer watcher.deinit();

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    jobs.state.inner.ended = .{ .ctx = &watcher, .send = Watcher.noop, .on_progress = Watcher.onProgress };

    var ready: Io.Event = .unset;
    var done: Io.Event = .unset;
    defer done.set(testing.io);
    const Runner = struct {
        ready: *Io.Event,
        done: *Io.Event,

        const Self = @This();

        fn run(handle: Jobs.Handle, raw: *anyopaque) Jobs.Outcome {
            const self: *Self = @ptrCast(@alignCast(raw));
            handle.setProgress("step 1\nignored line 2");
            self.ready.set(handle.io());
            self.done.waitUncancelable(handle.io());
            return .{ .status = .completed };
        }

        fn noopDeinit(_: Allocator, _: Io, _: *anyopaque) void {}
    };
    var runner: Runner = .{ .ready = &ready, .done = &done };
    const id = try jobs.startTask("a1", .{
        .call_id = "c1",
        .tool = "worker",
        .label = "run task",
        .started = Io.Clock.awake.now(testing.io),
        .state = &runner,
        .run = Runner.run,
        .deinit = Runner.noopDeinit,
    });
    ready.waitUncancelable(testing.io);

    try testing.expectEqual(@as(usize, 1), watcher.calls);
    try testing.expectEqualStrings("step 1", watcher.last_text.items);
    const seq1 = watcher.last_seq;

    // Matching sequence installs custom display; stale sequence is ignored.
    const block1: tools.content.Block = try .init(testing.allocator, try tools.content.text(arena, "styled-1"));
    defer block1.deinit(testing.allocator);
    jobs.setDisplay(id, seq1, block1);

    const snaps1 = try jobs.snapshot(arena);
    try testing.expectEqual(@as(usize, 1), snaps1.len);
    try testing.expectEqualStrings("step 1", snaps1[0].progress);
    try testing.expectEqualStrings("styled-1", snaps1[0].display.text);

    // Next progress update bumps seq; stale seq1 display must not overwrite.
    jobs.setProgress(id, "step 2");
    try testing.expect(watcher.last_seq > seq1);
    try testing.expectEqualStrings("step 2", watcher.last_text.items);

    const stale: tools.content.Block = try .init(testing.allocator, try tools.content.text(arena, "stale"));
    defer stale.deinit(testing.allocator);
    jobs.setDisplay(id, seq1, stale);

    const summaries = try jobs.list(arena, "a1");
    try testing.expectEqual(@as(usize, 1), summaries.len);
    try testing.expectEqualStrings("step 2", summaries[0].progress);

    const snaps2 = try jobs.snapshot(arena);
    try testing.expectEqualStrings("", snaps2[0].display.text);

    // Finishing clears progress + display and rejects any late setDisplay.
    const seq2 = watcher.last_seq;
    done.set(testing.io);
    var abort: Latch = .{};
    try testing.expect((try jobs.wait(arena, "a1", id, 5000, &abort, null)) != null);

    jobs.setDisplay(id, seq2, stale);
    const snaps3 = try jobs.snapshot(arena);
    try testing.expectEqualStrings("", snaps3[0].progress);
    try testing.expectEqualStrings("", snaps3[0].display.text);
}

test "job__status, job__output, and job__wait report live progress and activity age" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;
    const Sim = @import("../testing/Sim.zig");
    var seeds = Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var builder: Registry.Builder = try .init(arena);
        const reg = builder.registry();

        const Watcher = struct {
            calls: usize = 0,
            const Self = @This();
            fn noop(
                _: *anyopaque,
                _: []const u8,
                _: []const u8,
                _: u32,
                _: []const u8,
                _: []const tools.content.Part,
            ) void {}
            fn onProgress(
                raw: *anyopaque,
                _: []const u8,
                _: u32,
                _: u64,
                _: []const u8,
                _: []const u8,
                _: []const u8,
                _: []const u8,
            ) void {
                const self: *Self = @ptrCast(@alignCast(raw));
                self.calls += 1;
            }
        };
        var watcher: Watcher = .{};

        var jobs: Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        jobs.state.inner.ended = .{ .ctx = &watcher, .send = Watcher.noop, .on_progress = Watcher.onProgress };

        var done: Io.Event = .unset;
        defer done.set(io);
        const Runner = struct {
            done: *Io.Event,
            const Self = @This();
            fn run(handle: Jobs.Handle, raw: *anyopaque) Jobs.Outcome {
                const self: *Self = @ptrCast(@alignCast(raw));
                self.done.waitUncancelable(handle.io());
                return .{ .status = .completed };
            }
            fn noopDeinit(_: Allocator, _: Io, _: *anyopaque) void {}
        };
        var runner: Runner = .{ .done = &done };
        const id = try jobs.startTask("a1", .{
            .call_id = "c1",
            .tool = "my__worker",
            .label = "run task",
            .started = Io.Clock.awake.now(io),
            .state = &runner,
            .run = Runner.run,
            .deinit = Runner.noopDeinit,
        });

        var abort: Latch = .{};
        const ctx: tools.Context = .{
            .env = .{
                .io = io,
                .gpa = testing.allocator,
                .environ = .empty,
                .metadata = .{ .agent_id = "a1" },
            },
            .call = .{ .abort = &abort },
            .runtime = .{ .direct_jobs = &jobs },
        };

        try io.sleep(.fromSeconds(2), .awake);
        const before = reg.call(ctx, arena, "job__status", "{\"id\":1}");
        try testing.expect(!before.is_error);
        try testing.expect(std.mem.find(u8, before.text, "active ") == null);
        try testing.expectEqualStrings("running \u{00b7} 2.0s", try tools.content.plain(arena, before.summary));
        try testing.expectEqual(tools.content.Role.added, before.summary[0].style.role);
        try testing.expectEqualStrings(
            "**run task** `my.worker`\n\n| Status | Elapsed |\n| --- | --- |\n| running | 2.0s |",
            before.body[0].bundle.markdown().?,
        );
        const before_json = try std.json.parseFromSliceLeaky(std.json.Value, arena, before.details_json, .{});
        try testing.expect(before_json.object.get("progress") == null);
        try testing.expect(before_json.object.get("active_ago") == null);

        jobs.setProgress(id, "phase 1");
        try testing.expectEqual(@as(usize, 1), watcher.calls);
        try io.sleep(.fromSeconds(3), .awake);

        const asFloat = struct {
            fn get(val: std.json.Value) f64 {
                return switch (val) {
                    .float => |f| f,
                    .integer => |i| @floatFromInt(i),
                    else => unreachable,
                };
            }
        }.get;

        const single = reg.call(ctx, arena, "job__status", "{\"id\":1}");
        try testing.expect(std.mem.find(u8, single.text, "(my.worker)") != null);
        try testing.expect(std.mem.find(u8, single.text, "active 3.00s ago") != null);
        try testing.expect(std.mem.find(u8, single.text, "phase 1") != null);
        try testing.expectEqualStrings(
            "running \u{00b7} 5.0s (active 3.0s ago) \u{00b7} phase 1",
            try tools.content.plain(arena, single.summary),
        );
        try testing.expectEqual(@as(usize, 1), single.body.len);
        try testing.expectEqualStrings(
            "**run task** `my.worker`\n\n| Status | Elapsed | Last active | Activity |\n" ++
                "| --- | --- | --- | --- |\n| running | 5.0s | 3.0s ago | phase 1 |",
            single.body[0].bundle.markdown().?,
        );
        const single_json = try std.json.parseFromSliceLeaky(std.json.Value, arena, single.details_json, .{});
        try testing.expectEqualStrings("my.worker", single_json.object.get("tool").?.string);
        try testing.expectEqualStrings("phase 1", single_json.object.get("progress").?.string);
        try testing.expectApproxEqAbs(@as(f64, 3.0), asFloat(single_json.object.get("active_ago").?), 0.05);

        const listed = reg.call(ctx, arena, "job__status", "{}");
        try testing.expect(std.mem.find(u8, listed.text, "(my.worker)") != null);
        try testing.expect(std.mem.find(u8, listed.text, "active 3.00s ago") != null);
        try testing.expect(std.mem.find(u8, listed.text, "phase 1") != null);
        try testing.expectEqualStrings("1 running", try tools.content.plain(arena, listed.summary));
        try testing.expectEqualStrings(
            "| Job | Tool | Status | Elapsed | Active | Detail |\n" ++
                "| --- | --- | --- | --- | --- | --- |\n" ++
                "| **#1** | `my.worker` | running | 5.0s | 3.0s ago | phase 1 |",
            listed.body[0].bundle.markdown().?,
        );

        const out = reg.call(ctx, arena, "job__output", "{\"id\":1}");
        try testing.expect(std.mem.find(u8, out.text, "active 3.00s ago") != null);
        try testing.expect(std.mem.find(u8, out.text, "phase 1") != null);
        try testing.expectEqualStrings(
            "running \u{00b7} 5.0s (active 3.0s ago) \u{00b7} phase 1",
            try tools.content.plain(arena, out.summary),
        );
        try testing.expectEqual(@as(usize, 1), out.body.len);
        try testing.expectEqualStrings(
            "**run task** `my.worker`\n\n| Status | Elapsed | Last active | Activity |\n" ++
                "| --- | --- | --- | --- |\n| running | 5.0s | 3.0s ago | phase 1 |",
            out.body[0].bundle.markdown().?,
        );
        const out_json = try std.json.parseFromSliceLeaky(std.json.Value, arena, out.details_json, .{});
        try testing.expectEqualStrings("phase 1", out_json.object.get("progress").?.string);
        try testing.expectApproxEqAbs(@as(f64, 3.0), asFloat(out_json.object.get("active_ago").?), 0.05);

        jobs.setProgress(id, "phase 1");
        try testing.expectEqual(@as(usize, 1), watcher.calls);
        const refreshed = reg.call(ctx, arena, "job__status", "{\"id\":1}");
        const refreshed_json = try std.json.parseFromSliceLeaky(std.json.Value, arena, refreshed.details_json, .{});
        try testing.expectApproxEqAbs(@as(f64, 0.0), asFloat(refreshed_json.object.get("active_ago").?), 0.05);

        const waited = reg.call(ctx, arena, "job__wait", "{\"id\":1,\"timeout\":1}");
        try testing.expect(std.mem.find(u8, waited.text, "phase 1") != null);
        try testing.expect(std.mem.find(u8, waited.text, "active 1.00s ago") != null);

        done.set(io);
        const finished = reg.call(ctx, arena, "job__wait", "{\"id\":1,\"timeout\":5}");
        try testing.expectEqualStrings(
            "completed \u{00b7} 6.0s",
            try tools.content.plain(arena, finished.summary),
        );
        try testing.expectEqualStrings(
            "**run task** `my.worker`\n\n| Status | Elapsed |\n| --- | --- |\n| completed | 6.0s |",
            finished.body[0].bundle.markdown().?,
        );
        const finished_json = try std.json.parseFromSliceLeaky(std.json.Value, arena, finished.details_json, .{});
        try testing.expect(finished_json.object.get("progress") == null);
        try testing.expect(finished_json.object.get("active_ago") == null);
    }
}

test "job status rendering formats durations, escapes Markdown, warns when quiet, and replays cleanly" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0.0s", formatDuration(&buf, -5.0));
    try testing.expectEqualStrings("0.0s", formatDuration(&buf, std.math.nan(f64)));
    try testing.expectEqualStrings("0.0s", formatDuration(&buf, std.math.inf(f64)));
    try testing.expectEqualStrings("59.9s", formatDuration(&buf, 59.9));
    try testing.expectEqualStrings("1m 00s", formatDuration(&buf, 60.0));
    try testing.expectEqualStrings("2m 14s", formatDuration(&buf, 134.2));
    try testing.expectEqualStrings("1h 05m", formatDuration(&buf, 3900.0));
    try testing.expectEqualStrings("9999h 00m", formatDuration(&buf, 1e30));

    const quiet = try renderReport(arena, "", .{
        .job = 3,
        .tool = "my.worker",
        .label = "check | `a` *b*\nc",
        .status = .running,
        .elapsed = 134.2,
        .active_ago = 35.0,
        .progress = "step 2 \u{00b7} read_file | *all*",
    });
    try testing.expectEqual(tools.content.Role.warning, quiet.summary[0].style.role);
    try testing.expectEqualStrings(
        "running \u{00b7} 2m 14s (active 35.0s ago) \u{00b7} step 2 \u{00b7} read_file | *all*",
        try tools.content.plain(arena, quiet.summary),
    );
    try testing.expectEqualStrings(
        "**check \\| \\`a\\` \\*b\\* c** `my.worker`\n\n" ++
            "| Status | Elapsed | Last active | Activity |\n" ++
            "| --- | --- | --- | --- |\n" ++
            "| running | 2m 14s | 35.0s ago | step 2 \u{00b7} read\\_file \\| \\*all\\* |",
        quiet.body[0].bundle.markdown().?,
    );

    const raw_label = try formatStatus(arena, .{
        .id = 4,
        .tool = "my__worker",
        .label = "my__worker",
        .status = null,
        .elapsed_ms = 1200,
    });
    try testing.expect(raw_label.label == null);
    const raw_rendered = try renderReport(arena, raw_label.text, try jobData(arena, raw_label));
    try testing.expectStringStartsWith(raw_rendered.body[0].bundle.markdown().?, "**Job 4** `my.worker`");

    const stopped = try renderReport(arena, "stopped job 5", .{ .job = 5, .status = .stopped });
    try testing.expectEqualStrings("stopped", try tools.content.plain(arena, stopped.summary));
    try testing.expectEqualStrings(
        "**Job 5**\n\n| Status |\n| --- |\n| stopped |",
        stopped.body[0].bundle.markdown().?,
    );

    const legacy = try renderReport(arena, "[job 6 is running, elapsed 1.00s]", .{ .job = 6, .status = .running });
    try testing.expectEqualStrings("running", try tools.content.plain(arena, legacy.summary));
    try testing.expectEqualStrings(
        "**Job 6**\n\n| Status |\n| --- |\n| running |",
        legacy.body[0].bundle.markdown().?,
    );

    const mixed_text =
        "job 1 (bash): running (5.00s, active 1.00s ago)\n" ++
        "job 2 completed after 4.00s (agent.spawn)\n" ++
        "job 3 failed after 2.00s (bash)\n" ++
        "job 4 was stopped after 1.00s (bash)";
    const mixed_summary = try renderListSummaryFromText(arena, mixed_text);
    try testing.expectEqualStrings(
        "1 running \u{00b7} 1 completed \u{00b7} 1 failed \u{00b7} 1 stopped",
        try tools.content.plain(arena, mixed_summary),
    );

    const list_out = try formatList(arena, &.{
        .{ .id = 1, .tool = "my__worker", .label = "my__worker", .status = null, .elapsed_ms = 5000 },
    });
    const list_json = try std.json.Stringify.valueAlloc(arena, try jobData(arena, list_out), .{
        .emit_null_optional_fields = false,
    });
    const parsed_list = try std.json.parseFromSliceLeaky(
        status_tool.Data,
        arena,
        list_json,
        .{ .ignore_unknown_fields = true },
    );
    const replayed_list = try status_tool.renderResult(arena, list_out.text, parsed_list);
    try testing.expectEqualStrings("1 running", try tools.content.plain(arena, replayed_list.summary));
    try testing.expectEqualStrings(
        "| Job | Tool | Status | Elapsed | Detail |\n| --- | --- | --- | --- | --- |\n" ++
            "| **#1** | `my.worker` | running | 5.0s | \u{2014} |",
        replayed_list.body[0].bundle.markdown().?,
    );
}

test "Jobs.setMaxRunning caps concurrent running jobs and frees capacity on completion" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    jobs.setMaxRunning(2);

    var release: Io.Event = .unset;
    defer release.set(testing.io);
    const Waiter = struct {
        io: Io,
        gate: *Io.Event,

        const Self = @This();

        fn run(handle: Jobs.Handle, raw: *anyopaque) Jobs.Outcome {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.gate.waitUncancelable(handle.io());
            return .{ .status = .completed };
        }

        fn noopDeinit(_: Allocator, _: Io, _: *anyopaque) void {}

        fn task(self: *Self) Jobs.Task {
            return .{
                .tool = "test",
                .label = "wait",
                .started = Io.Clock.awake.now(self.io),
                .state = self,
                .run = run,
                .deinit = noopDeinit,
            };
        }
    };
    var waiter: Waiter = .{ .io = testing.io, .gate = &release };
    const id1 = try jobs.startTask("a", waiter.task());
    const id2 = try jobs.startTask("a", waiter.task());
    try testing.expect(!jobs.hasCapacity());
    try testing.expectError(error.TooManyJobs, jobs.startTask("a", waiter.task()));

    release.set(testing.io);
    var abort: Latch = .{};
    try testing.expect((try jobs.wait(arena, "a", id1, 5000, &abort, null)) != null);
    try testing.expect((try jobs.wait(arena, "a", id2, 5000, &abort, null)) != null);
    try testing.expect(jobs.hasCapacity());

    const id3 = try jobs.startTask("a", waiter.task());
    try testing.expect((try jobs.wait(arena, "a", id3, 5000, &abort, null)) != null);
    jobs.setMaxRunning(null);
    try testing.expect(jobs.hasCapacity());
}

test "Jobs.runDetachable returns the foreground result directly without creating a job" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const FastTool = struct {
        fn exec(_: *const tools.Tool, ctx: tools.Context, a: Allocator, _: []const u8) tools.Result {
            ctx.show("hello\n");
            return .{
                .text = "done",
                .details_json = "{\"ok\":true}",
                .summary = tools.content.text(a, "summary") catch &.{},
                .body = tools.content.markdownBody(a, "body") catch &.{},
            };
        }

        const tool: tools.Tool = .{
            .name = "fast",
            .description = "returns immediately",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .execute = exec,
        };
    };

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    var detach: Latch = .{};
    const Capture = struct {
        buf: std.ArrayList(u8) = .empty,
        gpa: Allocator,

        const Self = @This();

        fn send(raw: *anyopaque, _: []const u8, text: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            // ziglint-ignore: Z026
            self.buf.appendSlice(self.gpa, text) catch {};
        }
    };
    var cap: Capture = .{ .gpa = testing.allocator };
    defer cap.buf.deinit(testing.allocator);

    const ctx: tools.Context = .{
        .env = .{
            .io = testing.io,
            .gpa = testing.allocator,
            .environ = .empty,
            .metadata = .{ .agent_id = "s" },
        },
        .call = .{
            .abort = &abort,
            .output = .{ .ctx = &cap, .send = Capture.send },
        },
        .runtime = .{ .direct_jobs = &jobs },
        .turn = .{ .detach = &detach },
    };

    const result = jobs.runDetachable(ctx, arena, &FastTool.tool, "{}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("done", result.text);
    try testing.expectEqualStrings("{\"ok\":true}", result.details_json);
    try testing.expectEqualStrings("hello\n", cap.buf.items);
    try testing.expectEqual(@as(usize, 0), (try jobs.list(arena, "s")).len);
}

test "Jobs.runDetachable moves a running tool to a background job with its output so far" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const State = struct {
        started: Io.Event = .unset,
        release: Io.Event = .unset,
    };
    var state: State = .{};
    const SlowTool = struct {
        fn exec(self_tool: *const tools.Tool, ctx: tools.Context, a: Allocator, _: []const u8) tools.Result {
            const st: *State = @ptrCast(@alignCast(self_tool.ctx.?));
            ctx.show("before\n");
            st.started.set(ctx.env.io);
            st.release.waitUncancelable(ctx.env.io);
            ctx.show("after\n");
            return tools.plainResult(a, "finished in background", false);
        }
    };
    const tool: tools.Tool = .{
        .name = "slow",
        .description = "waits for release",
        .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
        .ctx = &state,
        .execute = SlowTool.exec,
    };

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    var detach: Latch = .{};
    const Trigger = struct {
        fn run(io: Io, st: *State, d: *Latch) void {
            st.started.waitUncancelable(io);
            d.set(io);
        }
    };
    var trigger = try testing.io.concurrent(Trigger.run, .{ testing.io, &state, &detach });
    defer trigger.await(testing.io);

    const ephemeral_summary = try testing.allocator.dupe(u8, "slow run");
    const ctx: tools.Context = .{
        .env = .{
            .io = testing.io,
            .gpa = testing.allocator,
            .environ = .empty,
            .metadata = .{ .agent_id = "s" },
        },
        .call = .{
            .abort = &abort,
            .call_id = "c1",
            .call_summary = ephemeral_summary,
        },
        .runtime = .{ .direct_jobs = &jobs },
        .turn = .{ .detach = &detach },
    };

    const moved = jobs.runDetachable(ctx, arena, &tool, "{}");
    testing.allocator.free(ephemeral_summary);
    try testing.expect(!moved.is_error);
    try testing.expect(std.mem.find(u8, moved.text, "job 1") != null);

    state.release.set(testing.io);
    const waited = (try jobs.wait(arena, "s", 1, 5000, &abort, null)).?;
    try testing.expectEqual(Jobs.Status.completed, waited.report.status.?);
    try testing.expect(std.mem.find(u8, waited.report.text, "after\n") != null);
    try testing.expect(std.mem.find(u8, waited.report.text, "finished in background") != null);
}

test "Jobs.runDetachable stops a running tool before detach and after detach" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const WaitState = struct {
        started: Io.Event = .unset,
    };
    const WaitTool = struct {
        fn exec(self_tool: *const tools.Tool, ctx: tools.Context, a: Allocator, _: []const u8) tools.Result {
            const st: *WaitState = @ptrCast(@alignCast(self_tool.ctx.?));
            st.started.set(ctx.env.io);
            _ = ctx.call.abort.wait(ctx.env.io, .none);
            return tools.plainResult(a, "stopped", true);
        }
    };

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();

    {
        var st: WaitState = .{};
        const tool: tools.Tool = .{
            .name = "waiter",
            .description = "waits for abort",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .ctx = &st,
            .execute = WaitTool.exec,
        };
        var abort: Latch = .{};
        var detach: Latch = .{};
        const Stopper = struct {
            fn run(io: Io, s: *WaitState, a: *Latch) void {
                s.started.waitUncancelable(io);
                a.set(io);
            }
        };
        var stopper = try testing.io.concurrent(Stopper.run, .{ testing.io, &st, &abort });
        defer stopper.await(testing.io);
        const ctx: tools.Context = .{
            .env = .{
                .io = testing.io,
                .gpa = testing.allocator,
                .environ = .empty,
                .metadata = .{ .agent_id = "s" },
            },
            .call = .{ .abort = &abort },
            .runtime = .{ .direct_jobs = &jobs },
            .turn = .{ .detach = &detach },
        };
        const res = jobs.runDetachable(ctx, arena, &tool, "{}");
        try testing.expect(res.is_error);
        try testing.expectEqualStrings("stopped", res.text);
        try testing.expectEqual(@as(usize, 0), (try jobs.list(arena, "s")).len);
    }

    {
        var st: WaitState = .{};
        const tool: tools.Tool = .{
            .name = "waiter",
            .description = "waits for abort",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .ctx = &st,
            .execute = WaitTool.exec,
        };
        var abort: Latch = .{};
        var detach: Latch = .{};
        const Detacher = struct {
            fn run(io: Io, s: *WaitState, d: *Latch) void {
                s.started.waitUncancelable(io);
                d.set(io);
            }
        };
        var detacher = try testing.io.concurrent(Detacher.run, .{ testing.io, &st, &detach });
        defer detacher.await(testing.io);
        const ctx: tools.Context = .{
            .env = .{
                .io = testing.io,
                .gpa = testing.allocator,
                .environ = .empty,
                .metadata = .{ .agent_id = "s" },
            },
            .call = .{ .abort = &abort },
            .runtime = .{ .direct_jobs = &jobs },
            .turn = .{ .detach = &detach },
        };
        const res = jobs.runDetachable(ctx, arena, &tool, "{}");
        try testing.expect(!res.is_error);
        try testing.expectEqual(Jobs.StopResult.stopped, jobs.stop("s", 1));
        const waited = (try jobs.wait(arena, "s", 1, 5000, &abort, null)).?;
        try testing.expectEqual(Jobs.Status.stopped, waited.report.status.?);
    }
}

test "background and detached jobs route display and notify through Runtime with refcounting" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Recorded = struct {
        const Self = @This();
        mutex: Io.Mutex = .init,
        refs: usize = 0,
        display_count: usize = 0,
        notify_count: usize = 0,
        last_surface: [32]u8 = undefined,
        last_surface_len: usize = 0,
        last_agent: [32]u8 = undefined,
        last_agent_len: usize = 0,
        last_notice: [64]u8 = undefined,
        last_notice_len: usize = 0,

        fn onEnd(_: *anyopaque, _: []const u8, _: []const u8, _: u32, _: []const u8, _: tools.content.Body) void {}

        fn retain(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.refs += 1;
        }

        fn release(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.refs -= 1;
        }

        fn onDisplay(
            raw: *anyopaque,
            agent_id: []const u8,
            item: tools.Display.Item,
        ) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.display_count += 1;
            const surf = item.surface orelse "";
            @memcpy(self.last_surface[0..surf.len], surf);
            self.last_surface_len = surf.len;
            @memcpy(self.last_agent[0..agent_id.len], agent_id);
            self.last_agent_len = agent_id.len;
        }

        fn onNotify(raw: *anyopaque, agent_id: []const u8, _: tools.Notify.Level, text: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.notify_count += 1;
            @memcpy(self.last_notice[0..text.len], text);
            self.last_notice_len = text.len;
            @memcpy(self.last_agent[0..agent_id.len], agent_id);
            self.last_agent_len = agent_id.len;
        }

        fn runtime(self: *Self, agent_id: []const u8) tools.Runtime {
            return .{
                .ptr = self,
                .agent_id = agent_id,
                .vtable = &.{
                    .retain = retain,
                    .release = release,
                    .display = onDisplay,
                    .notify = onNotify,
                },
            };
        }
    };

    var rec: Recorded = .{};
    {
        var jobs: Jobs = .init(gpa, io);
        defer jobs.deinit();
        jobs.listen(.{ .ctx = &rec, .send = Recorded.onEnd });

        const BgEmit = struct {
            fn exec(_: *const tools.Tool, ctx: tools.Context, _: Allocator, _: []const u8) tools.Result {
                const rt = ctx.runtime orelse return .{ .text = "missing", .is_error = true };
                rt.display(.{
                    .surface = "bg",
                    .mime = tools.content.mime_plain,
                    .data = "hello",
                }) catch return .{ .text = "emit failed", .is_error = true };
                rt.notify(.info, "bg-notice");
                return .{ .text = "ok" };
            }
        };
        const bg_tool: tools.Tool = .{
            .name = "bg_emit",
            .description = "emits display and notify",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .execute = BgEmit.exec,
        };
        var abort: Latch = .{};
        const bg_ctx: tools.Context = .{
            .env = .{
                .io = io,
                .gpa = gpa,
                .environ = .empty,
                .metadata = .{ .agent_id = "s1" },
            },
            .call = .{ .abort = &abort },
            .runtime = rec.runtime("s1").withJobs(&jobs),
        };
        const bg_id = try jobs.startCall(bg_ctx, &bg_tool, "{}");
        const bg_done = (try jobs.wait(arena, "s1", bg_id, 5000, &abort, null)).?;
        try testing.expectEqual(Jobs.Status.completed, bg_done.report.status.?);
        try testing.expectEqual(@as(usize, 1), rec.display_count);
        try testing.expectEqual(@as(usize, 1), rec.notify_count);
        try testing.expectEqualStrings("bg", rec.last_surface[0..rec.last_surface_len]);
        try testing.expectEqualStrings("bg-notice", rec.last_notice[0..rec.last_notice_len]);
        try testing.expectEqualStrings("s1", rec.last_agent[0..rec.last_agent_len]);

        const DetachEmitState = struct {
            started: Io.Event = .unset,
            proceed: Io.Event = .unset,
        };
        const DetachEmit = struct {
            fn exec(tool: *const tools.Tool, ctx: tools.Context, _: Allocator, _: []const u8) tools.Result {
                const st: *DetachEmitState = @ptrCast(@alignCast(tool.ctx.?));
                st.started.set(ctx.env.io);
                st.proceed.waitUncancelable(ctx.env.io);
                const rt = ctx.runtime orelse return .{ .text = "missing", .is_error = true };
                rt.display(.{
                    .surface = "det",
                    .mime = tools.content.mime_plain,
                    .data = "after detach",
                }) catch return .{ .text = "emit failed", .is_error = true };
                rt.notify(.warning, "det-notice");
                return .{ .text = "ok" };
            }
        };
        var st: DetachEmitState = .{};
        const det_tool: tools.Tool = .{
            .name = "det_emit",
            .description = "emits display and notify after detach",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .ctx = &st,
            .execute = DetachEmit.exec,
        };
        var detach: Latch = .{};
        const Detacher = struct {
            fn run(run_io: Io, state: *DetachEmitState, d: *Latch) void {
                state.started.waitUncancelable(run_io);
                d.set(run_io);
            }
        };
        var detacher = try io.concurrent(Detacher.run, .{ io, &st, &detach });
        defer detacher.await(io);
        const det_ctx: tools.Context = .{
            .env = .{
                .io = io,
                .gpa = gpa,
                .environ = .empty,
                .metadata = .{ .agent_id = "s2" },
            },
            .call = .{ .abort = &abort },
            .runtime = rec.runtime("s2").withJobs(&jobs),
            .turn = .{ .detach = &detach },
        };
        const det_res = jobs.runDetachable(det_ctx, arena, &det_tool, "{}");
        try testing.expect(!det_res.is_error);
        st.proceed.set(io);
        const det_done = (try jobs.wait(arena, "s2", bg_id + 1, 5000, &abort, null)).?;
        try testing.expectEqual(Jobs.Status.completed, det_done.report.status.?);
        try testing.expectEqual(@as(usize, 2), rec.display_count);
        try testing.expectEqual(@as(usize, 2), rec.notify_count);
        try testing.expectEqualStrings("det", rec.last_surface[0..rec.last_surface_len]);
        try testing.expectEqualStrings("det-notice", rec.last_notice[0..rec.last_notice_len]);
        try testing.expectEqualStrings("s2", rec.last_agent[0..rec.last_agent_len]);
    }
    try testing.expectEqual(@as(usize, 0), rec.refs);
}

test "snapshotCall preserves empty allowlist and permits dynamically added tools under deny policy" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Dummy = struct {
        const Self = @This();
        added: bool = false,
        fn exec(_: *const tools.Tool, _: tools.Context, _: Allocator, _: []const u8) tools.Result {
            return .{ .text = "ok" };
        }
        const tool: tools.Tool = .{
            .name = "probe",
            .description = "probe",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .execute = exec,
        };
        const blocked: tools.Tool = .{
            .name = "blocked",
            .description = "blocked",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .execute = exec,
        };
        const later: tools.Tool = .{
            .name = "gw__later",
            .description = "added later",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .execute = exec,
        };

        fn list(ctx_raw: *anyopaque, a: Allocator) Allocator.Error![]const *const tools.Tool {
            const self: *Self = @ptrCast(@alignCast(ctx_raw));
            if (!self.added) return &.{};
            const items = try a.alloc(*const tools.Tool, 1);
            items[0] = &later;
            return items;
        }
    };

    const Registry = @import("registry.zig").Registry;
    var builder: Registry.Builder = try .init(arena);
    try builder.register(Dummy.tool);
    try builder.register(Dummy.blocked);
    var reg = builder.registry();
    var dyn: Dummy = .{};
    reg.dynamic = .{
        .ctx = &dyn,
        .list = Dummy.list,
        .settle = struct {
            fn f(_: *anyopaque, _: *Latch, _: Io.Duration) Registry.Settled {
                return .ready;
            }
        }.f,
    };

    var abort: Latch = .{};
    const restricted_ctx: tools.Context = .{
        .env = .{ .io = io, .gpa = gpa, .environ = .empty },
        .call = .{ .abort = &abort },
        .runtime = .{
            .tools = .{
                .registry = &reg,
                .policy = .{ .allow = &.{} },
            },
        },
    };

    var bare = try restricted_ctx.snapshot(arena);
    defer bare.release();
    try testing.expect(bare.runtime.?.tools.?.find("probe") == null);

    var pending_latch: Latch = .{};
    var state: CallState = .{
        .arena = .init(gpa),
        .tool = &Dummy.tool,
        .ctx = undefined,
        .args_json = "",
        .restart_point = .{ .pending = &pending_latch },
    };
    defer {
        state.ctx.release();
        state.arena.deinit();
    }
    try snapshotCall(&state, restricted_ctx, "{}");
    const snap_tools = state.ctx.runtime.?.tools.?;
    try testing.expect(snap_tools.find("probe") == null);

    var dyn_state: CallState = .{
        .arena = .init(gpa),
        .tool = &Dummy.tool,
        .ctx = undefined,
        .args_json = "",
        .restart_point = .{ .pending = &pending_latch },
    };
    defer {
        dyn_state.ctx.release();
        dyn_state.arena.deinit();
    }
    {
        const blocked_copy = try gpa.dupe(u8, "blocked");
        defer gpa.free(blocked_copy);
        const deny_slice = [_][]const u8{blocked_copy};
        const policy_ctx: tools.Context = .{
            .env = .{ .io = io, .gpa = gpa, .environ = .empty },
            .call = .{ .abort = &abort },
            .runtime = .{
                .tools = .{
                    .registry = &reg,
                    .policy = .{ .deny = &deny_slice },
                },
            },
        };
        try snapshotCall(&dyn_state, policy_ctx, "{}");
    }
    const dyn_tools = dyn_state.ctx.runtime.?.tools.?;
    try testing.expect(dyn_tools.find("probe") != null);
    try testing.expect(dyn_tools.find("blocked") == null);
    try testing.expect(dyn_tools.find("gw__later") == null);

    dyn.added = true;
    try testing.expect(dyn_tools.find("gw__later") != null);
    try testing.expect(dyn_tools.find("blocked") == null);
}

test "Jobs.runDetachable revokes Turn capabilities after detach and preserves foreground on TooManyJobs" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var jobs: Jobs = .init(gpa, io);
    defer jobs.deinit();

    const TurnProbe = struct {
        const Self = @This();
        started: Io.Event = .unset,
        proceed: Io.Event = .unset,
        cd_calls: usize = 0,
        activity_calls: usize = 0,
        before_cd_ok: bool = false,
        post_detach_cd_err: bool = false,

        fn onCd(raw: *anyopaque, _: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.cd_calls += 1;
        }
        fn onActivity(raw: *anyopaque, _: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.activity_calls += 1;
        }
        fn exec(tool: *const tools.Tool, ctx: tools.Context, _: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            const turn = ctx.turn.?;
            self.before_cd_ok = if (turn.cd.?.change(turn.cd.?.ctx, "/before")) true else |_| false;
            turn.activity.?.set(turn.activity.?.ctx, "before");
            self.started.set(ctx.env.io);
            self.proceed.waitUncancelable(ctx.env.io);
            if (turn.cd.?.change(turn.cd.?.ctx, "/after")) |_| {} else |_| {
                self.post_detach_cd_err = true;
            }
            turn.activity.?.set(turn.activity.?.ctx, "after");
            return .{ .text = "done" };
        }
    };

    var probe: TurnProbe = .{};
    const tool: tools.Tool = .{
        .name = "turn_probe",
        .description = "checks Turn revocation on detach",
        .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
        .ctx = &probe,
        .execute = TurnProbe.exec,
    };
    var abort: Latch = .{};
    var detach: Latch = .{};

    const Detacher = struct {
        fn run(run_io: Io, p: *TurnProbe, d: *Latch) void {
            p.started.waitUncancelable(run_io);
            d.set(run_io);
        }
    };
    var detacher = try io.concurrent(Detacher.run, .{ io, &probe, &detach });
    defer detacher.await(io);

    const ctx: tools.Context = .{
        .env = .{
            .io = io,
            .gpa = gpa,
            .environ = .empty,
            .metadata = .{ .agent_id = "s" },
        },
        .call = .{ .abort = &abort },
        .runtime = .{ .direct_jobs = &jobs },
        .turn = .{
            .cd = .{ .ctx = &probe, .change = TurnProbe.onCd },
            .activity = .{ .ctx = &probe, .set = TurnProbe.onActivity },
            .detach = &detach,
        },
    };
    const moved = jobs.runDetachable(ctx, arena, &tool, "{}");
    try testing.expect(!moved.is_error);
    try testing.expectEqual(@as(usize, 1), probe.cd_calls);
    try testing.expectEqual(@as(usize, 1), probe.activity_calls);

    probe.proceed.set(io);
    const done = (try jobs.wait(arena, "s", 1, 5000, &abort, null)).?;
    try testing.expectEqual(Jobs.Status.completed, done.report.status.?);
    try testing.expect(probe.before_cd_ok);
    try testing.expect(probe.post_detach_cd_err);
    try testing.expectEqual(@as(usize, 1), probe.cd_calls);
    try testing.expectEqual(@as(usize, 1), probe.activity_calls);

    jobs.setMaxRunning(0);
    var full_probe: TurnProbe = .{};
    const full_tool: tools.Tool = .{
        .name = "turn_probe_full",
        .description = "checks foreground survives TooManyJobs",
        .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
        .ctx = &full_probe,
        .execute = TurnProbe.exec,
    };
    var full_detach: Latch = .{};
    const NotifyGate = struct {
        const Self = @This();
        io: Io,
        hit: Io.Event = .unset,

        fn onNotify(raw: *anyopaque, _: []const u8, _: tools.Notify.Level, _: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.hit.set(self.io);
        }
    };
    var notify_gate: NotifyGate = .{ .io = io };
    const notify_vtable: tools.Runtime.VTable = .{ .notify = NotifyGate.onNotify };
    const FullDetacher = struct {
        fn run(run_io: Io, p: *TurnProbe, d: *Latch, gate: *NotifyGate) void {
            p.started.waitUncancelable(run_io);
            d.set(run_io);
            gate.hit.waitUncancelable(run_io);
            p.proceed.set(run_io);
        }
    };
    var full_detacher = try io.concurrent(
        FullDetacher.run,
        .{ io, &full_probe, &full_detach, &notify_gate },
    );
    defer full_detacher.await(io);
    const full_ctx: tools.Context = .{
        .env = .{ .io = io, .gpa = gpa, .environ = .empty, .metadata = .{ .agent_id = "s" } },
        .call = .{ .abort = &abort },
        .runtime = .{ .ptr = &notify_gate, .vtable = &notify_vtable, .direct_jobs = &jobs },
        .turn = .{
            .cd = .{ .ctx = &full_probe, .change = TurnProbe.onCd },
            .activity = .{ .ctx = &full_probe, .set = TurnProbe.onActivity },
            .detach = &full_detach,
        },
    };
    const stayed = jobs.runDetachable(full_ctx, arena, &full_tool, "{}");
    try testing.expect(notify_gate.hit.isSet());
    try testing.expect(!stayed.is_error);
    try testing.expectEqualStrings("done", stayed.text);
    try testing.expectEqual(@as(usize, 2), full_probe.cd_calls);
    try testing.expectEqual(@as(usize, 2), full_probe.activity_calls);
}

const Stepper = struct {
    var entered: Io.Event = .unset;

    fn execute(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
        return tools.continueWith(arena, .{ .phase = "wait" });
    }

    fn step(
        target_tool: *const tools.Tool,
        ctx: tools.Context,
        arena: Allocator,
        step_args: []const u8,
        saved: ?[]const u8,
    ) tools.Result {
        const state_json = saved orelse return execute(target_tool, ctx, arena, step_args);
        if (std.mem.eql(u8, state_json, "{\"phase\":\"wait\"}")) {
            var wake: Io.Event = .unset;
            var on_abort: Latch.Listener = .{ .event = &wake };
            ctx.call.abort.listen(ctx.env.io, &on_abort);
            defer ctx.call.abort.unlisten(ctx.env.io, &on_abort);
            entered.set(ctx.env.io);
            if (!ctx.call.abort.isSet()) wake.waitUncancelable(ctx.env.io);
            return tools.plainResult(arena, "stopped", true);
        }
        return tools.plainResult(arena, arena.print("resumed at {s}", .{state_json}) catch "", false);
    }

    const tool: tools.Tool = .{
        .name = "stepper",
        .description = "Waits in a continue stage.",
        .parameters_json = "{}",
        .advance = step,
    };
};

test "a tool receives its arguments at each accepted checkpoint and resumes without replaying launch" {
    const testing = std.testing;
    const Trace = struct {
        const Self = @This();
        const args = "{\"region\":\"west\"}";
        const second = "{\"count\":2}";
        const deadline: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
        io: Io,
        began: u32 = 0,
        first: Io.Event = .unset,
        proceed: Io.Event = .unset,
        last: Io.Event = .unset,
        settle: Io.Event = .unset,
        sent: Io.Event = .unset,
        deliver: Io.Event = .unset,

        fn step(
            target: *const tools.Tool,
            ctx: tools.Context,
            arena: Allocator,
            input: []const u8,
            saved: ?[]const u8,
        ) tools.Result {
            const self: *Self = @ptrCast(@alignCast(target.ctx orelse unreachable));
            if (!std.mem.eql(u8, input, args)) return tools.fail(arena, "changed arguments", .{});
            const state = saved orelse {
                self.began += 1;
                return tools.continueWith(arena, false);
            };
            if (std.mem.eql(u8, state, "false")) {
                self.first.set(ctx.env.io);
                self.proceed.waitTimeout(ctx.env.io, deadline) catch return tools.fail(arena, "timed out", .{});
                return tools.continueWith(arena, .{ .count = 2 });
            }
            if (!std.mem.eql(u8, state, second)) return tools.fail(arena, "wrong state", .{});
            self.last.set(ctx.env.io);
            self.settle.waitTimeout(ctx.env.io, deadline) catch return tools.fail(arena, "timed out", .{});
            return tools.plainResult(arena, arena.print("{s} {s}", .{ input, state }) catch "", false);
        }

        fn send(raw: *anyopaque, _: []const u8, _: []const u8, _: u32, _: []const u8, _: tools.content.Body) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.sent.set(self.io);
            self.deliver.waitUncancelable(self.io);
        }
    };
    var trace: Trace = .{ .io = testing.io };
    const target: tools.Tool = .{
        .name = "trace",
        .parameters_json = "{}",
        .description = "Waits at two checkpoints.",
        .advance = Trace.step,
        .ctx = &trace,
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    jobs.listen(.{ .ctx = &trace, .send = Trace.send });
    defer trace.deliver.set(testing.io);
    defer trace.settle.set(testing.io);
    defer trace.proceed.set(testing.io);
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty },
        .call = .{ .abort = &abort },
    };
    _ = try jobs.startCall(ctx, &target, Trace.args);
    try trace.first.waitTimeout(testing.io, Trace.deadline);
    const first = try jobs.continuing(arena, "");
    try testing.expectEqual(1, first.len);
    try testing.expectEqualStrings(Trace.args, first[0].args_json);
    try testing.expectEqualStrings("false", first[0].state);
    try testing.expect(!first[0].steps_ended);
    trace.proceed.set(testing.io);
    try trace.last.waitTimeout(testing.io, Trace.deadline);
    const last = try jobs.continuing(arena, "");
    try testing.expectEqual(1, last.len);
    try testing.expectEqualStrings(Trace.args, last[0].args_json);
    try testing.expectEqualStrings(Trace.second, last[0].state);
    try testing.expect(!last[0].steps_ended);
    trace.settle.set(testing.io);
    try trace.sent.waitTimeout(testing.io, Trace.deadline);
    const delivering = try jobs.continuing(arena, "");
    try testing.expectEqual(1, delivering.len);
    try testing.expect(delivering[0].steps_ended);
    try testing.expectEqualStrings(Trace.second, delivering[0].state);
    trace.deliver.set(testing.io);
    jobs.shutdown();
    try testing.expectEqual(1, try jobs.resumeCall(ctx, &target, last[0]));
    const resumed = (try jobs.wait(arena, "", 1, 5000, &abort, null)).?;
    try testing.expectEqual(Jobs.Status.completed, resumed.report.status.?);
    try testing.expectEqualStrings(Trace.args ++ " " ++ Trace.second, resumed.report.text);
    try testing.expectEqual(1, trace.began);
}

test "preparation waits for the wrapper checkpoint before parking a cooperative job" {
    const testing = std.testing;
    const Probe = struct {
        const Self = @This();
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
        io: Io,
        entered: Io.Event = .unset,
        woke: Io.Event = .unset,
        joined: Io.Event = .unset,
        returned: Io.Event = .unset,
        accept: Io.Event = .unset,
        ready: Io.Event = .unset,
        sent: Io.Event = .unset,
        resumed: usize = 0,

        fn step(
            target: *const tools.Tool,
            ctx: tools.Context,
            arena: Allocator,
            _: []const u8,
            saved: ?[]const u8,
        ) tools.Result {
            const self: *Self = @ptrCast(@alignCast(target.ctx.?));
            const state = saved orelse return tools.continueWith(arena, false);
            if (std.mem.eql(u8, state, "false")) {
                const pending = ctx.call.registerCheckpointWait().?;
                var wake: Io.Event = .unset;
                var listener: Latch.Listener = .{ .event = &wake };
                pending.listen(self.io, &listener);
                defer pending.unlisten(self.io, &listener);
                self.entered.set(self.io);
                wake.waitTimeout(self.io, timeout) catch return tools.fail(arena, "no preparation", .{});
                self.woke.set(self.io);
                self.joined.waitTimeout(self.io, timeout) catch return tools.fail(arena, "not joined", .{});
                self.returned.set(self.io);
                self.accept.waitTimeout(self.io, timeout) catch return tools.fail(arena, "not accepted", .{});
                return tools.continueWith(arena, .{ .inner = false, .label = "outer" });
            }
            self.resumed += 1;
            return tools.plainResult(arena, "resumed", false);
        }

        fn notify(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.ready.set(self.io);
        }

        fn send(raw: *anyopaque, _: []const u8, _: []const u8, _: u32, _: []const u8, _: tools.content.Body) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.sent.set(self.io);
        }
    };
    for ([_]bool{ false, true }) |stop| {
        var dir: tools.TestDir = try .init(testing.io);
        defer dir.deinit();
        var probe: Probe = .{ .io = testing.io };
        const target: tools.Tool = .{
            .name = "outer",
            .description = "Forwards a wait.",
            .parameters_json = "{}",
            .advance = Probe.step,
            .ctx = &probe,
        };
        var jobs: Jobs = .init(testing.allocator, testing.io);
        defer jobs.deinit();
        defer jobs.cancelPreparation();
        defer probe.accept.set(testing.io);
        defer probe.joined.set(testing.io);
        jobs.listen(.{ .ctx = &probe, .send = Probe.send, .on_safe_wait = Probe.notify });
        var ctx = dir.context();
        ctx.env.metadata.agent_id = "s";
        const id = try jobs.startCall(ctx, &target, "{}");
        try probe.entered.waitTimeout(testing.io, Probe.timeout);
        jobs.setWatchSafeWait(true);
        jobs.prepare();
        try probe.woke.waitTimeout(testing.io, Probe.timeout);
        try testing.expectEqual(1, jobs.runningUnresumable());
        probe.joined.set(testing.io);
        try probe.returned.waitTimeout(testing.io, Probe.timeout);
        try testing.expectEqual(1, jobs.runningUnresumable());
        probe.accept.set(testing.io);
        try probe.ready.waitTimeout(testing.io, Probe.timeout);
        try testing.expectEqual(0, jobs.runningUnresumable());
        try testing.expect(!jobs.preparationFailed());
        try testing.expect(!probe.sent.isSet());
        const records = try jobs.continuing(dir.arena(), "s");
        try testing.expectEqual(1, records.len);
        try testing.expectEqual(id, records[0].id);
        try testing.expectEqualStrings("outer", records[0].tool);
        try testing.expectEqualStrings("{\"inner\":false,\"label\":\"outer\"}", records[0].state);
        try testing.expect(!records[0].steps_ended);
        if (stop) _ = jobs.stop("s", id);
        jobs.cancelPreparation();
        jobs.cancelPreparation();
        try probe.sent.waitTimeout(testing.io, Probe.timeout);
        try testing.expectEqual(@as(usize, if (stop) 0 else 1), probe.resumed);
        const report = (try jobs.read(dir.arena(), "s", id)).?;
        try testing.expectEqual(if (stop) Jobs.Status.stopped else Jobs.Status.completed, report.status.?);
    }
}

test "a rejected checkpoint excludes the previous state while job delivery waits" {
    const testing = std.testing;
    const Probe = struct {
        const Self = @This();
        io: Io,
        allocator: *testing.FailingAllocator,
        scenario: enum { malformed, oversized, oom, mixed },
        entered: Io.Event = .unset,
        sent: Io.Event = .unset,
        release: Io.Event = .unset,
        advanced: bool = false,

        fn execute(_: *const tools.Tool, _: tools.Context, _: Allocator, _: []const u8) tools.Result {
            return .{ .text = "", .next = "false" };
        }

        fn step(
            target: *const tools.Tool,
            ctx: tools.Context,
            arena: Allocator,
            step_args: []const u8,
            saved: ?[]const u8,
        ) tools.Result {
            const state = saved orelse return execute(target, ctx, arena, step_args);
            const probe: *Self = @ptrCast(@alignCast(target.ctx orelse unreachable));
            if (!std.mem.eql(u8, state, "false")) {
                probe.advanced = true;
                return tools.plainResult(arena, "unreachable", false);
            }
            const pending = ctx.call.registerCheckpointWait().?;
            var wake: Io.Event = .unset;
            var listener: Latch.Listener = .{ .event = &wake };
            pending.listen(probe.io, &listener);
            defer pending.unlisten(probe.io, &listener);
            probe.entered.set(probe.io);
            wake.waitUncancelable(probe.io);
            switch (probe.scenario) {
                .malformed => return .{ .text = "", .next = "{" },
                .oversized => {
                    const big = arena.alloc(u8, tools.max_continue_state_bytes + 1) catch unreachable;
                    @memset(big, '1');
                    return .{ .text = "", .next = big };
                },
                .oom => {
                    probe.allocator.fail_index = probe.allocator.alloc_index;
                    return .{ .text = "", .next = "0" };
                },
                .mixed => return .{ .text = "failed", .is_error = true, .next = "0" },
            }
        }

        fn send(raw: *anyopaque, _: []const u8, _: []const u8, _: u32, _: []const u8, _: tools.content.Body) void {
            const probe: *Self = @ptrCast(@alignCast(raw));
            probe.sent.set(probe.io);
            probe.release.waitUncancelable(probe.io);
        }
    };
    for (std.meta.tags(@FieldType(Probe, "scenario"))) |scenario| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var probe: Probe = .{ .io = testing.io, .scenario = scenario, .allocator = &failing };
        var jobs: Jobs = .init(failing.allocator(), testing.io);
        defer jobs.deinit();
        jobs.listen(.{ .ctx = &probe, .send = Probe.send });
        defer probe.release.set(testing.io);
        var abort: Latch = .{};
        const ctx: tools.Context = .{
            .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty },
            .call = .{ .abort = &abort },
        };
        const tool: tools.Tool = .{
            .name = "checkpoint",
            .parameters_json = "{}",
            .description = "Rejects the second checkpoint.",
            .advance = Probe.step,
            .ctx = &probe,
        };
        defer jobs.prepare();
        _ = try jobs.startCall(ctx, &tool, "{}");
        try probe.entered.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        jobs.prepare();
        try probe.sent.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        try testing.expectEqual(0, (try jobs.continuing(storage.allocator(), "")).len);
        try testing.expect(!probe.advanced);
        try testing.expect(jobs.preparationFailed());
        const report = (try jobs.read(storage.allocator(), "", 1)).?;
        try testing.expectEqual(Jobs.Status.failed, report.status.?);
        if (scenario == .oom) try testing.expect(failing.has_induced_failure);
    }
}

test "a job in a continue stage is listed for a restart and does not block it" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(Stepper.tool);
    const reg = builder.registry();

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty, .metadata = .{ .agent_id = "s" } },
        .call = .{ .abort = &abort, .call_id = "c1" },
        .runtime = .{ .direct_jobs = &jobs },
    };
    Stepper.entered = .unset;
    try testing.expect(!reg.call(ctx, arena, "stepper", "{\"background\":true}").is_error);
    try Stepper.entered.waitTimeout(testing.io, .{
        .duration = .{ .raw = .fromSeconds(5), .clock = .awake },
    });

    try testing.expectEqual(1, jobs.running());
    try testing.expectEqual(0, jobs.runningNonYieldable());
    try testing.expectEqual(0, jobs.runningUnresumable());
    const listed = try jobs.continuing(arena, "s");
    try testing.expectEqual(1, listed.len);
    try testing.expectEqual(1, listed[0].id);
    try testing.expectEqualStrings("stepper", listed[0].tool);
    try testing.expectEqualStrings("c1", listed[0].call_id);
    try testing.expectEqualStrings("{}", listed[0].args_json);
    try testing.expectEqualStrings("{\"phase\":\"wait\"}", listed[0].state);
    try testing.expectEqual(0, (try jobs.continuing(arena, "other")).len);
}

test "a job validates the argument and state limits independently before resume" {
    const testing = std.testing;
    const gpa = testing.allocator;
    try testing.expectError(error.MissingArguments, Jobs.validateCheckpoint(gpa, null, "false", ""));
    try testing.expectError(error.InvalidArguments, Jobs.validateCheckpoint(gpa, "{", "false", ""));
    try testing.expectError(error.InvalidState, Jobs.validateCheckpoint(gpa, "{}", "", ""));
    try testing.expectError(error.InvalidState, Jobs.validateCheckpoint(gpa, "{}", "false null", ""));
    try testing.expectError(error.InvalidState, Jobs.validateCheckpoint(gpa, "{}", "false", "{"));
    var none = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var nested: [128]u8 = undefined;
    @memset(nested[0..64], '[');
    @memset(nested[64..], ']');
    try testing.expectError(error.OutOfMemory, Jobs.validateCheckpoint(none.allocator(), "{}", &nested, ""));
    const args = try gpa.alloc(u8, Jobs.max_restart_args_bytes + 1);
    defer gpa.free(args);
    @memset(args, ' ');
    @memcpy(args[0..2], "{}");
    try testing.expectError(error.ArgumentsTooLarge, Jobs.validateCheckpoint(gpa, args, "false", ""));
    try Jobs.validateCheckpoint(gpa, args[0..Jobs.max_restart_args_bytes], "false", "");
    const state = args[0 .. tools.max_continue_state_bytes + 1];
    try testing.expectError(error.InvalidState, Jobs.validateCheckpoint(gpa, "null", state, ""));
    try Jobs.validateCheckpoint(gpa, "null", state[0..tools.max_continue_state_bytes], "");
}

test "a restored job owns the original arguments separately from the next state" {
    const testing = std.testing;
    const io = testing.io;
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = io, .gpa = testing.allocator, .environ = .empty, .metadata = .{ .agent_id = "child" } },
        .call = .{ .abort = &abort },
    };
    Stepper.entered = .unset;
    {
        var input: std.heap.ArenaAllocator = .init(testing.allocator);
        defer input.deinit();
        const source = input.allocator();
        const record: Jobs.Continuing = try owned.dupe(source, Jobs.Continuing{
            .id = 92,
            .tool = "public",
            .label = "pause here",
            .call_id = "c3",
            .args_json = "{\"background\":false,\"x\":null}",
            .state = "{\"phase\":\"wait\"}",
        });
        try testing.expectEqual(92, try jobs.resumeCall(ctx, &Stepper.tool, record));
    }
    try Stepper.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    var saved: std.heap.ArenaAllocator = .init(testing.allocator);
    defer saved.deinit();
    const records = try jobs.continuing(saved.allocator(), "child");
    jobs.shutdown();
    try testing.expectEqual(1, records.len);
    try testing.expectEqual(92, records[0].id);
    try testing.expectEqualStrings("public", records[0].tool);
    try testing.expectEqualStrings("pause here", records[0].label);
    try testing.expectEqualStrings("c3", records[0].call_id);
    try testing.expectEqualStrings("{\"background\":false,\"x\":null}", records[0].args_json);
    try testing.expectEqualStrings("{\"phase\":\"wait\"}", records[0].state);
}

test "a resumed job keeps its id and runs its continue stage from the saved state" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Registry.Builder = try .init(arena);
    const reg = builder.registry();

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty, .metadata = .{ .agent_id = "s" } },
        .call = .{ .abort = &abort },
        .runtime = .{ .direct_jobs = &jobs },
    };
    const id = try jobs.resumeCall(ctx, &Stepper.tool, .{
        .args_json = "{}",
        .id = 7,
        .tool = "stepper",
        .label = "stepper",
        .call_id = "c1",
        .state = "{\"n\":2}",
    });
    try testing.expectEqual(7, id);
    const done = reg.call(ctx, arena, "job__wait", "{\"id\":7,\"timeout\":5}");
    try testing.expect(std.mem.find(u8, done.text, "resumed at {\"n\":2}") != null);

    const gone = try jobs.resumeCall(ctx, null, .{
        .args_json = "{}",
        .id = 8,
        .tool = "gone",
        .label = "gone",
        .call_id = "c2",
        .state = "{}",
    });
    const failed = reg.call(ctx, arena, "job__wait", "{\"id\":8,\"timeout\":5}");
    try testing.expectEqual(8, gone);
    try testing.expect(std.mem.find(u8, failed.text, "cannot resume: the tool gone is not available") != null);
}

test "a new job does not take an id reserved for a job that resumes later" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty, .metadata = .{ .agent_id = "s" } },
        .call = .{ .abort = &abort },
        .runtime = .{ .direct_jobs = &jobs },
    };
    jobs.reserveId(1);
    const fresh = try jobs.startCall(ctx, &Stepper.tool, "{}");
    const resumed = try jobs.resumeCall(ctx, &Stepper.tool, .{
        .args_json = "{}",
        .id = 1,
        .tool = "stepper",
        .label = "stepper",
        .call_id = "c1",
        .state = "{\"n\":1}",
    });
    try testing.expectEqual(2, fresh);
    try testing.expectEqual(1, resumed);
    _ = try jobs.wait(arena, "s", resumed, 5_000, &abort, null);
    abort.set(testing.io);
}

test "an automatic launch returns the initial result and continues in a job" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;
    const Later = struct {
        var first_ran_in_turn: bool = false;

        fn execute(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            first_ran_in_turn = ctx.call.job_id == null;
            var result = tools.continueWith(arena, .{ .n = 1 });
            result.text = "started";
            result.has_result = true;
            result.details_json = "{\"number\":1}";
            return result;
        }

        fn step(
            target_tool: *const tools.Tool,
            ctx: tools.Context,
            arena: Allocator,
            step_args: []const u8,
            saved: ?[]const u8,
        ) tools.Result {
            if (saved == null) return execute(target_tool, ctx, arena, step_args);
            if (ctx.call.job_id == null) return tools.plainResult(arena, "not in a job", true);
            return tools.plainResult(arena, "finished", false);
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "later",
        .description = "Continues later.",
        .parameters_json = "{\"type\":\"object\",\"properties\":" ++
            "{\"background\":{\"type\":\"boolean\"}}}",
        .advance = Later.step,
    });
    const reg = builder.registry();

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty, .metadata = .{ .agent_id = "s" } },
        .call = .{ .abort = &abort },
        .runtime = .{ .direct_jobs = &jobs },
    };
    const started = reg.call(ctx, arena, "later", "{}");
    try testing.expect(!started.is_error);
    try testing.expect(Later.first_ran_in_turn);
    try testing.expect(started.next == null);
    try testing.expectEqualStrings(
        "started\n[job 1 continues in the background; check or stop it with the job__* tools]",
        started.text,
    );
    try testing.expectEqualStrings("{\"job\":1,\"result\":{\"number\":1}}", started.details_json);
    const done = reg.call(ctx, arena, "job__wait", "{\"id\":1,\"timeout\":5}");
    try testing.expect(std.mem.find(u8, done.text, "finished") != null);
}

test "Jobs.reserveId and resumeCall reject zero and max u32 ids without overflowing" {
    const testing = std.testing;
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty, .metadata = .{ .agent_id = "s" } },
        .call = .{ .abort = &abort },
        .runtime = .{ .direct_jobs = &jobs },
    };

    jobs.reserveId(0);
    jobs.reserveId(std.math.maxInt(u32));
    try testing.expectError(error.InvalidId, jobs.resumeCall(ctx, &Stepper.tool, .{
        .args_json = "{}",
        .id = 0,
        .tool = "stepper",
        .label = "stepper",
        .call_id = "c0",
        .state = "{\"n\":1}",
    }));
    try testing.expectError(error.InvalidId, jobs.resumeCall(ctx, &Stepper.tool, .{
        .args_json = "{}",
        .id = std.math.maxInt(u32),
        .tool = "stepper",
        .label = "stepper",
        .call_id = "cmax",
        .state = "{\"n\":1}",
    }));

    const first = try jobs.startCall(ctx, &Stepper.tool, "{}");
    try testing.expectEqual(1, first);
    abort.set(testing.io);
    jobs.shutdown();

    jobs.reserveId(std.math.maxInt(u32) - 1);
    const near_max = try jobs.resumeCall(ctx, &Stepper.tool, .{
        .args_json = "{}",
        .id = std.math.maxInt(u32) - 1,
        .tool = "stepper",
        .label = "stepper",
        .call_id = "cnear",
        .state = "{\"n\":1}",
    });
    try testing.expectEqual(std.math.maxInt(u32) - 1, near_max);
    try testing.expectError(error.InvalidId, jobs.startCall(ctx, &Stepper.tool, "{}"));
    jobs.shutdown();
}

test "a failed launch never retries an initial effect" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;
    const Flexible = struct {
        const Self = @This();
        continued: bool = false,
        effects: usize = 0,

        fn execute(target: *const tools.Tool, _: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            if (std.mem.find(u8, args_json, "\"finish\":true") != null) {
                return tools.plainResult(arena, "immediate", false);
            }
            const self: *Self = @ptrCast(@alignCast(target.ctx.?));
            self.effects += 1;
            return .{ .text = "started", .next = "1" };
        }

        fn step(
            self_tool: *const tools.Tool,
            context: tools.Context,
            arena: Allocator,
            step_args: []const u8,
            saved: ?[]const u8,
        ) tools.Result {
            if (saved == null) return execute(self_tool, context, arena, step_args);
            const self: *Self = @ptrCast(@alignCast(self_tool.ctx.?));
            self.continued = true;
            return tools.plainResult(arena, "finished", false);
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: Flexible = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "flexible",
        .description = "Optionally continues in background.",
        .parameters_json = "{\"type\":\"object\",\"properties\":" ++
            "{\"background\":{\"type\":\"boolean\"}}}",
        .ctx = &state,
        .advance = Flexible.step,
    });
    const reg = builder.registry();

    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    jobs.setMaxRunning(0);
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty, .metadata = .{ .agent_id = "s" } },
        .call = .{ .abort = &abort },
        .runtime = .{ .direct_jobs = &jobs },
    };

    const immediate = reg.call(ctx, arena, "flexible", "{\"finish\":true}");
    try testing.expect(!immediate.is_error);
    try testing.expectEqualStrings("immediate", immediate.text);
    try testing.expect(!state.continued);

    const limited = reg.call(ctx, arena, "flexible", "{}");
    try testing.expect(limited.is_error);
    try testing.expectEqual(1, state.effects);
    try testing.expect(std.mem.find(u8, limited.text, "maximum running jobs reached") != null);
    try testing.expect(!state.continued);

    const no_jobs_ctx: tools.Context = .{
        .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty, .metadata = .{ .agent_id = "s" } },
        .call = .{ .abort = &abort },
    };
    const direct = reg.call(no_jobs_ctx, arena, "flexible", "{\"finish\":true}");
    try testing.expect(!direct.is_error);
    try testing.expectEqualStrings("immediate", direct.text);

    const unavailable = reg.call(no_jobs_ctx, arena, "flexible", "{}");
    try testing.expect(unavailable.is_error);
    try testing.expectEqual(2, state.effects);
    try testing.expect(std.mem.find(u8, unavailable.text, "background jobs are not available") != null);
    try testing.expect(!state.continued);
}

test "an eager launch prepares its response before the first effect" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;
    const Fixture = struct {
        const Self = @This();
        entered: Io.Event = .unset,
        release: Io.Event = .unset,
        effects: usize = 0,
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

        fn step(
            target: *const tools.Tool,
            ctx: tools.Context,
            arena: Allocator,
            args: []const u8,
            state: ?[]const u8,
        ) tools.Result {
            if (state != null) return tools.plainResult(arena, "done", false);
            const self: *Self = @ptrCast(@alignCast(target.ctx.?));
            self.effects += 1;
            if (std.mem.find(u8, args, "fail") != null) return tools.fail(arena, "failed step", .{});
            if (ctx.call.job_id != null) {
                self.entered.set(ctx.env.io);
                self.release.waitTimeout(ctx.env.io, timeout) catch return tools.fail(arena, "timeout", .{});
            }
            return tools.continueWith(arena, false);
        }
    };
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    var fixture: Fixture = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "gate",
        .description = "Gated step.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"fail\":{\"type\":\"boolean\"}}}",
        .ctx = &fixture,
        .advance = Fixture.step,
    });
    const registry = builder.registry();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    defer fixture.release.set(testing.io);
    jobs.setMaxRunning(1);
    var ctx = dir.context();
    ctx.runtime = .{ .direct_jobs = &jobs };
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var response: Jobs.Response = .{ .arena = failing.allocator(), .initial = null, .name = "gate" };
    try testing.expectError(error.OutOfMemory, jobs.launch(ctx, registry.find("gate").?, "{}", &response));
    try testing.expectEqual(0, jobs.running());
    try testing.expectEqual(0, fixture.effects);
    const started = registry.call(ctx, arena, "gate", "{\"background\":true}");
    try testing.expectEqualStrings("{\"job\":1}", started.details_json);
    try fixture.entered.waitTimeout(testing.io, Fixture.timeout);
    try testing.expectEqual(1, jobs.running());
    try testing.expect(registry.call(ctx, arena, "gate", "{\"background\":true}").is_error);
    fixture.release.set(testing.io);
    const waited = registry.call(ctx, arena, "job__wait", "{\"id\":1,\"timeout\":5}");
    try testing.expect(std.mem.find(u8, waited.text, "done") != null);
    try testing.expectEqual(1, fixture.effects);
    for ([_][]const u8{ "{}", "{\"background\":false}" }) |args| {
        try testing.expectEqualStrings("done", registry.call(ctx, arena, "gate", args).text);
    }
    for ([_][]const u8{ "{\"fail\":true}", "{\"fail\":true,\"background\":false}" }) |args| {
        try testing.expect(registry.call(ctx, arena, "gate", args).is_error);
    }
    const failed = registry.call(ctx, arena, "gate", "{\"fail\":true,\"background\":true}");
    try testing.expectEqualStrings("{\"job\":2}", failed.details_json);
    const report = registry.call(ctx, arena, "job__wait", "{\"id\":2,\"timeout\":5}");
    try testing.expect(std.mem.find(u8, report.details_json, "\"status\":\"failed\"") != null);
    try testing.expectEqual(6, fixture.effects);
}

test "a detached multi-stage call observes job stop during its continue stage" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;
    const Fixture = struct {
        step0_entered: Io.Event = .unset,
        step0_release: Io.Event = .unset,
        step1_entered: Io.Event = .unset,
        saw_abort: bool = false,
        saw_in_background: bool = false,

        const Self = @This();

        fn step(
            tool: *const tools.Tool,
            ctx: tools.Context,
            arena: Allocator,
            _: []const u8,
            state: ?[]const u8,
        ) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            if (state == null) {
                self.step0_entered.set(ctx.env.io);
                self.step0_release.waitUncancelable(ctx.env.io);
                return .{ .text = "offered", .next = "1" };
            }
            self.saw_in_background = ctx.call.in_background;
            self.step1_entered.set(ctx.env.io);
            _ = ctx.call.abort.wait(ctx.env.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
            self.saw_abort = ctx.call.abort.isSet();
            return tools.plainResult(arena, if (self.saw_abort) "stopped" else "timed out", self.saw_abort);
        }
    };

    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var fixture: Fixture = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "detach_step",
        .description = "Multi-step tool.",
        .parameters_json = "{}",
        .background = true,
        .ctx = &fixture,
        .advance = Fixture.step,
    });
    const registry = builder.registry();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var ctx = dir.context();
    ctx.runtime = .{ .direct_jobs = &jobs };
    var detach: Latch = .{};
    ctx.turn = .{ .detach = &detach };
    const tool = registry.find("detach_step").?;

    var runner = try testing.io.concurrent(Jobs.runForeground, .{
        &jobs,
        ctx,
        dir.arena(),
        tool,
        "{}",
        .offer,
    });
    defer fixture.step0_release.set(testing.io);
    try fixture.step0_entered.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    detach.set(testing.io);
    const detached = runner.await(testing.io);
    try testing.expect(!detached.is_error);
    try testing.expect(std.mem.find(u8, detached.details_json, "\"job\":1") != null);

    fixture.step0_release.set(testing.io);
    try fixture.step1_entered.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expectEqual(Jobs.StopResult.stopped, jobs.stop("", 1));
    const waited = (try jobs.wait(dir.arena(), "", 1, 5000, &dir.abort, null)).?;
    try testing.expectEqual(Jobs.Status.stopped, waited.report.status.?);
    try testing.expect(fixture.saw_abort);
    try testing.expect(fixture.saw_in_background);
}

test "a resumable multi-stage job without registerCheckpointWait parks in setNext on prepare" {
    const testing = std.testing;
    const Registry = @import("registry.zig").Registry;
    const Fixture = struct {
        step1_entered: Io.Event = .unset,
        step1_release: Io.Event = .unset,
        step2_entered: std.atomic.Value(bool) = .init(false),

        const Self = @This();

        fn step(
            tool: *const tools.Tool,
            ctx: tools.Context,
            arena: Allocator,
            _: []const u8,
            saved: ?[]const u8,
        ) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            if (saved == null) return tools.continueWith(arena, 1);
            if (std.mem.eql(u8, saved.?, "1")) {
                self.step1_entered.set(ctx.env.io);
                self.step1_release.waitUncancelable(ctx.env.io);
                return tools.continueWith(arena, 2);
            }
            self.step2_entered.store(true, .release);
            return tools.plainResult(arena, "done", false);
        }
    };

    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var fixture: Fixture = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "park_step",
        .description = "Multi-step tool.",
        .parameters_json = "{}",
        .background = true,
        .ctx = &fixture,
        .advance = Fixture.step,
    });
    const registry = builder.registry();
    var jobs: Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var ctx = dir.context();
    ctx.env.resumable = true;
    ctx.runtime = .{ .direct_jobs = &jobs };
    const tool = registry.find("park_step").?;
    var response: Jobs.Response = .{ .name = tool.name, .arena = dir.arena(), .initial = null };
    try jobs.launch(ctx, tool, "{}", &response);
    try fixture.step1_entered.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });

    jobs.prepare();
    fixture.step1_release.set(testing.io);
    var waited: u32 = 0;
    while (waited < 200) : (waited += 1) {
        const listed = try jobs.continuing(dir.arena(), "");
        if (listed.len == 1 and std.mem.eql(u8, listed[0].state, "2")) break;
        Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch break;
    }
    try testing.expect(!fixture.step2_entered.load(.acquire));

    jobs.cancelPreparation();
    const outcome = (try jobs.wait(dir.arena(), "", 1, 5000, &dir.abort, null)).?;
    try testing.expectEqual(Jobs.Status.completed, outcome.report.status.?);
    try testing.expect(fixture.step2_entered.load(.acquire));
}
