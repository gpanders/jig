//! Reads and stops the background jobs of bash.

const std = @import("std");
const tools = @import("../tools.zig");
const schema = @import("schema.zig");
const bash = @import("bash.zig");
const Jobs = @import("bash/jobs.zig").Jobs;

pub const definition = .{
    .name = "job",
    .description = "Read or stop a background job of bash. action=output returns what the job wrote since the last output and its status. If the output pipe does not close soon after the command exits, the job ends and the result warns that output may be incomplete. action=stop ends the job.",
    .prompt = &.{
        "Use job to read what a background command wrote since the last time, or to stop it.",
    },
    .Args = Args,
    .execute = execute,
};

pub const Action = enum { output, stop };

pub const Args = struct {
    action: schema.Enum(Action, .{ .description = "output reads the job; stop ends it." }),
    id: schema.Integer(.{ .description = "The number of the job.", .min = 1, .max = std.math.maxInt(u32) }),
};

pub const Data = bash.Data;
pub const resultData = bash.resultData;
pub const renderResult = bash.renderResult;

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !bash.Output {
    const id: u32 = @intCast(args.id.value);
    const jobs = ctx.jobs orelse return bash.invalid(ctx, "background jobs are not available here");

    if (args.action.value == .stop) {
        if (jobs.stop(id)) {
            return .{
                .text = try std.fmt.allocPrint(arena, "stopped job {d}", .{id}),
                .job = .{ .id = id, .state = .{ .ended = .stopped } },
            };
        }
        if (!jobs.exists(id)) {
            return bash.invalid(ctx, try std.fmt.allocPrint(arena, "there is no job {d}", .{id}));
        }
        return bash.invalid(ctx, try std.fmt.allocPrint(arena, "job {d} is not running", .{id}));
    }

    const report = try jobs.read(arena, id) orelse {
        return bash.invalid(ctx, try std.fmt.allocPrint(arena, "there is no job {d}", .{id}));
    };
    const seconds = @as(f64, @floatFromInt(report.elapsed_ms)) / std.time.ms_per_s;
    var line_buffer: [256]u8 = undefined;
    const line = if (report.status) |ended|
        try std.fmt.allocPrint(arena, "[{s}{s}]", .{
            bash.statusLine(&line_buffer, id, ended, seconds),
            if (report.incomplete) Jobs.incomplete_note else "",
        })
    else
        try std.fmt.allocPrint(arena, "[job {d} is running, elapsed {d:.2}s]", .{ id, seconds });
    const watch = if (ctx.sandbox) |limits| limits.watch else null;
    const denied = if (watch) |found| try found.record.take(arena, report.call) else &.{};
    const lines = try bash.explain(ctx, arena, denied);
    const shaped = try bash.shape(arena, report.text, report.text.len + report.omitted, lines, line, report.file);
    const file = report.file orelse bash.Spilled{};
    return .{
        .text = shaped.text,
        .output = shaped.output,
        .omitted = shaped.omitted,
        .denied = lines,
        .file = if (report.file != null and file.failure == null) file.path else null,
        .file_bytes = file.bytes,
        .file_total = file.total,
        .job = .{
            .id = id,
            .state = if (report.status) |ended| .{ .ended = ended } else .running,
        },
    };
}

/// Action performed on the target background job.
pub fn renderCall(arena: std.mem.Allocator, _: tools.RenderContext, args: Args) std.mem.Allocator.Error!tools.RenderedCall {
    const verb = if (args.action.value == .output) "output of job" else "stop job";
    return .{ .summary = try tools.content.text(arena, try std.fmt.allocPrint(arena, "{s} {d}", .{ verb, args.id.value })) };
}
