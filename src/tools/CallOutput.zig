//! The output that a tool call writes while it runs. It keeps the end of a
//! long output and saves all of it to a file.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const bash = @import("bash.zig");
const OutputFile = @import("bash/OutputFile.zig");
const tools = @import("tools.zig");

const CallOutput = @This();

const max_kept = 2 * tools.max_output_bytes;
const saved_prefix = "{\"jig:output\":";

gpa: Allocator,
call: tools.Call,
io: std.Io,
kept: std.ArrayList(u8) = .empty,
/// Every byte written, including the bytes no longer kept.
total: u64 = 0,
/// The start of the kept bytes that no UI shows yet.
pending: usize = 0,
file: ?OutputFile = null,

/// The output so far, as the state of a continue step holds it.
const Saved = struct {
    text: []const u8,
    total: u64,
    file_suffix: u16 = 0,
    file_bytes: u64 = 0,
};

const SavedState = struct {
    @"jig:output": Saved,
    state: std.json.Value,
};

/// An empty output of the call of `ctx`. Its file name is in `arena`.
pub fn init(gpa: Allocator, arena: Allocator, ctx: tools.Context) Allocator.Error!CallOutput {
    return .{
        .gpa = gpa,
        .call = ctx.call,
        .io = ctx.env.io,
        .file = if (ctx.env.spill) |spill| try .init(arena, spill, ctx.call.call_id) else null,
    };
}

pub fn deinit(self: *CallOutput) void {
    if (self.file) |*file| file.close(self.io);
    self.kept.deinit(self.gpa);
    self.* = undefined;
}

pub fn isEmpty(self: *const CallOutput) bool {
    return self.total == 0;
}

/// Appends `text` and shows each whole line.
pub fn write(self: *CallOutput, text: []const u8) Allocator.Error!void {
    try self.append(text);
    const unshown = self.kept.items[self.pending..];
    const end = (std.mem.findScalarLast(u8, unshown, '\n') orelse return) + 1;
    try self.show(end);
}

/// Appends `text`, of which only `rest` is not shown yet.
pub fn add(self: *CallOutput, text: []const u8, rest: []const u8) Allocator.Error!void {
    try self.flush();
    try self.append(text);
    self.pending = self.kept.items.len;
    if (rest.len > 0) self.call.show(rest);
}

/// Shows the partial line at the end.
pub fn flush(self: *CallOutput) Allocator.Error!void {
    try self.show(self.kept.items.len - self.pending);
}

fn show(self: *CallOutput, len: usize) Allocator.Error!void {
    if (len == 0) return;
    if (self.call.output != null) {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const cleaned = try bash.clean(scratch.allocator(), self.kept.items[self.pending..][0..len]);
        if (cleaned.len > 0) self.call.show(cleaned);
    }
    self.pending += len;
}

fn append(self: *CallOutput, text: []const u8) Allocator.Error!void {
    if (text.len == 0) return;
    try self.kept.appendSlice(self.gpa, text);
    self.total += text.len;
    if (self.file) |*file| {
        const items = self.kept.items;
        file.save(self.io, items, items[items.len - text.len ..], self.total, false);
    }
    if (self.kept.items.len <= max_kept) return;
    const over = self.kept.items.len - tools.max_output_bytes;
    self.kept.replaceRangeAssumeCapacity(0, over, "");
    self.pending -|= over;
}

/// The text for the model and the part of it that is not shown yet.
pub const Text = struct {
    all: []const u8,
    rest: []const u8,
    /// The file of an output that is too long for `all`.
    spilled: ?OutputFile.Spilled = null,
};

/// The output for the model, then `message` on a new line. A note replaces
/// the start of a long output.
pub fn finish(self: *CallOutput, arena: Allocator, message: []const u8) Allocator.Error!Text {
    const items = self.kept.items;
    const tail = items[items.len -| tools.max_output_bytes..];
    const kept = bash.lastLines(tail, tools.max_output_lines);
    const omitted = self.total - kept.len;
    var all: std.ArrayList(u8) = .empty;
    var spilled: ?OutputFile.Spilled = null;
    if (omitted > 0) {
        if (self.file) |*file| {
            if (self.total == items.len) file.save(self.io, items, "", self.total, true);
        }
        if (self.file) |*file| spilled = try file.spilled(arena, self.total);
        try bash.writeOmitted(arena, &all, omitted, kept.len < tail.len, spilled);
    }
    try all.appendSlice(arena, try bash.clean(arena, kept));
    var rest: std.ArrayList(u8) = .empty;
    try rest.appendSlice(arena, try bash.clean(arena, items[self.pending..]));
    if (message.len > 0) {
        const joined = items.len > 0 and items[items.len - 1] != '\n';
        for ([_]*std.ArrayList(u8){ &all, &rest }) |text| {
            if (joined) try text.append(arena, '\n');
            try text.appendSlice(arena, message);
        }
    }
    return .{ .all = all.items, .rest = rest.items, .spilled = spilled };
}

/// `state_json` with the output so far, for the next step of the call.
pub fn save(self: *CallOutput, arena: Allocator, state_json: []const u8) Allocator.Error![]const u8 {
    if (self.isEmpty()) return state_json;
    try self.flush();
    const items = self.kept.items;
    const saved: Saved = .{
        .text = items[items.len -| tools.max_output_bytes..],
        .total = self.total,
        .file_suffix = if (self.file) |file| file.suffix else 0,
        .file_bytes = if (self.file) |file| file.bytes else 0,
    };
    const json = try std.json.Stringify.valueAlloc(arena, saved, .{});
    return std.mem.concat(arena, u8, &.{ saved_prefix, json, ",\"state\":", state_json, "}" });
}

/// The most bytes that `state_json` may have. Output that
/// `save` put in it does not count toward the limit of the state.
pub fn maxStateBytes(state_json: []const u8) usize {
    if (!std.mem.startsWith(u8, state_json, saved_prefix)) return tools.max_continue_state_bytes;
    return tools.max_continue_state_bytes + 6 * tools.max_output_bytes + 1024;
}

/// Restores the output that `save` put in `state_json` and returns the state
/// without it.
pub fn restore(self: *CallOutput, arena: Allocator, state_json: []const u8) Allocator.Error![]const u8 {
    const saved = try parse(arena, state_json) orelse return state_json;
    const output = saved.@"jig:output";
    try self.kept.appendSlice(self.gpa, output.text);
    self.total = output.total;
    self.pending = self.kept.items.len;
    if (self.file) |*file| {
        file.suffix = output.file_suffix;
        file.bytes = output.file_bytes;
    }
    return std.json.Stringify.valueAlloc(arena, saved.state, .{});
}

/// The output that `save` put in `state_json`, or null when it holds none.
pub fn savedText(arena: Allocator, state_json: []const u8) Allocator.Error!?[]const u8 {
    const saved = try parse(arena, state_json) orelse return null;
    return try bash.clean(arena, saved.@"jig:output".text);
}

fn parse(arena: Allocator, state_json: []const u8) Allocator.Error!?SavedState {
    if (!std.mem.startsWith(u8, state_json, saved_prefix)) return null;
    return std.json.parseFromSliceLeaky(SavedState, arena, state_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

const testing = std.testing;

test "output saved with a continue state is restored in the next step" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{
            .io = testing.io,
            .environ = .empty,
            .spill = .{ .dir = tmp.dir, .sub_path = "out", .path = "/abs/out" },
        },
        .call = .{ .abort = &abort, .call_id = "c1" },
    };

    const line: [99]u8 = @splat('x');
    const long = line ++ "\n";
    var state: []const u8 = "{\"n\":1}";
    {
        var first: CallOutput = try .init(testing.allocator, arena, ctx);
        defer first.deinit();
        try testing.expectEqualStrings(state, try first.save(arena, state));
        for (0..tools.max_output_bytes / long.len + 1) |_| try first.write(long);
        state = try first.save(arena, state);
    }
    try testing.expectStringEndsWith((try savedText(arena, state)).?, long);

    var second: CallOutput = try .init(testing.allocator, arena, ctx);
    defer second.deinit();
    try testing.expectEqualStrings("{\"n\":1}", try second.restore(arena, state));
    try second.write("last\n");
    const text = try second.finish(arena, "failed");
    try testing.expectStringEndsWith(text.all, long ++ "last\nfailed");
    try testing.expectEqualStrings("failed", text.rest);
    try testing.expect(std.mem.find(u8, text.all, "/abs/out/c1.txt") != null);
    const file = try tmp.dir.readFileAlloc(testing.io, "out/c1.txt", arena, .limited(1 << 20));
    try testing.expectEqual(second.total, file.len);
    try testing.expectStringEndsWith(file, long ++ "last\n");
}
