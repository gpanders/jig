//! Runs one `Agent` in WebAssembly and steps it with sample events, so a
//! page can run the real state machine.
//!
//! A step writes JSON to the output buffer: the agent after the event and
//! labels of the commands that the event returned. An event that the agent
//! does not accept in its state fails an assertion, and the module traps.

const std = @import("std");

const Agent = @import("../core/Agent.zig");

/// Every sample event, in declaration order.
const events = samples(Agent.Event);

var agent: Agent = .{};
var output: [16 * 1024]u8 = undefined;

/// Returns the address of the output buffer.
export fn outputPtr() [*]const u8 {
    return &output;
}

/// Returns the address of the agent, for snapshots.
export fn agentPtr() *Agent {
    return &agent;
}

/// Returns the size of the agent in bytes.
export fn agentSize() usize {
    return @sizeOf(Agent);
}

/// Returns the number of sample events.
export fn eventCount() u32 {
    return events.len;
}

/// Writes the label of sample event `index` and returns its length.
export fn eventLabel(index: u32) usize {
    var writer: std.Io.Writer = .fixed(&output);
    label(&writer, events[index]) catch @trap();
    return writer.end;
}

/// Returns the number of agent states.
export fn stateCount() u32 {
    return @typeInfo(Agent.State).@"union".field_names.len;
}

/// Writes the name of agent state `index`, in declaration order, and returns
/// its length.
export fn stateName(index: u32) usize {
    const names = @typeInfo(Agent.State).@"union".field_names;
    var writer: std.Io.Writer = .fixed(&output);
    switch (index) {
        inline 0...names.len - 1 => |i| writer.writeAll(names[i]) catch @trap(),
        else => @trap(),
    }
    return writer.end;
}

/// Writes the agent as JSON and returns its length.
export fn agentJson() usize {
    return write(agent);
}

/// Replaces the agent with a new idle one.
export fn reset() void {
    agent = .{};
}

/// Sets whether background jobs started by the agent still run.
export fn setJobs(running: bool) void {
    var buffer: [Agent.max_commands]Agent.Command = undefined;
    var commands: Agent.Commands = .initBuffer(&buffer);
    agent.handle(.{ .jobs_running = running }, &commands);
}

/// Handles sample event `index`. Writes the agent and the commands as JSON
/// and returns the length.
export fn step(index: u32) usize {
    var buffer: [Agent.max_commands]Agent.Command = undefined;
    var commands: Agent.Commands = .initBuffer(&buffer);
    agent.handle(events[index], &commands);
    var writer: std.Io.Writer = .fixed(&output);
    writeStep(&writer, commands.items) catch @trap();
    return writer.end;
}

fn write(value: anytype) usize {
    var writer: std.Io.Writer = .fixed(&output);
    std.json.Stringify.value(value, .{}, &writer) catch @trap();
    return writer.end;
}

fn writeStep(writer: *std.Io.Writer, commands: []const Agent.Command) std.Io.Writer.Error!void {
    try writer.writeAll("{\"agent\":");
    try std.json.Stringify.value(agent, .{}, writer);
    try writer.writeAll(",\"commands\":[");
    for (commands, 0..) |command, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeByte('"');
        try label(writer, command);
        try writer.writeByte('"');
    }
    try writer.writeAll("]}");
}

/// Writes `value` as text: a union as its tag path, then its payload; a
/// struct as `{name: value, ...}`.
fn label(writer: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .void => {},
        .bool, .int => try writer.print("{}", .{value}),
        .@"enum" => try writer.writeAll(@tagName(value)),
        .optional => if (value) |inner| try label(writer, inner) else try writer.writeAll("null"),
        .@"union" => switch (value) {
            inline else => |payload, tag| {
                try writer.writeAll(@tagName(tag));
                const Payload = @TypeOf(payload);
                switch (@typeInfo(Payload)) {
                    .void => {},
                    .@"union" => {
                        try writer.writeByte('.');
                        try label(writer, payload);
                    },
                    else => {
                        try writer.writeByte(' ');
                        try label(writer, payload);
                    },
                }
            },
        },
        .@"struct" => |info| {
            try writer.writeByte('{');
            inline for (info.field_names, 0..) |name, i| {
                if (i > 0) try writer.writeAll(", ");
                try writer.print("{s}: ", .{name});
                try label(writer, @field(value, name));
            }
            try writer.writeByte('}');
        },
        else => @compileError("no label for " ++ @typeName(T)),
    }
}

/// Returns sample values of `T`: every enum tag, both booleans, the integers
/// 0 to 2, and every combination of the fields of a struct or union.
fn samples(comptime T: type) []const T {
    comptime {
        @setEvalBranchQuota(100_000);
        return switch (@typeInfo(T)) {
            .void => &.{{}},
            .bool => &.{ false, true },
            .int => &.{ 0, 1, 2 },
            .@"enum" => |info| blk: {
                var out: [info.field_values.len]T = undefined;
                for (info.field_values, &out) |field, *value| value.* = @fromBackingInt(@intCast(field));
                const result = out;
                break :blk &result;
            },
            .optional => |info| &[_]T{null} ++ optionals(T, samples(info.child)),
            .@"struct" => |info| blk: {
                var out: []const T = &.{defaults(T)};
                for (info.field_names, info.field_types) |name, Field| {
                    var next: []const T = &.{};
                    for (out) |base| for (samples(Field)) |sample| {
                        var value = base;
                        @field(value, name) = sample;
                        next = next ++ &[_]T{value};
                    };
                    out = next;
                }
                break :blk out;
            },
            .@"union" => |info| blk: {
                var out: []const T = &.{};
                for (info.field_names, info.field_types) |name, Field| for (samples(Field)) |sample| {
                    out = out ++ &[_]T{@unionInit(T, name, sample)};
                };
                break :blk out;
            },
            else => @compileError("no samples for " ++ @typeName(T)),
        };
    }
}

fn optionals(comptime T: type, comptime values: anytype) []const T {
    comptime {
        var out: []const T = &.{};
        for (values) |value| out = out ++ &[_]T{value};
        return out;
    }
}

fn defaults(comptime T: type) T {
    comptime {
        const info = @typeInfo(T).@"struct";
        var value: T = undefined;
        for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
            if (attrs.defaultValue(Field)) |default| @field(value, name) = default;
        }
        return value;
    }
}
