const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const comments = @import("comments.zig");
const Source = @import("Source.zig");

pub const Verdict = enum {
    approved,
    agent,
    pushed,
    unknown,

    fn reason(verdict: Verdict) []const u8 {
        return switch (verdict) {
            .approved => "approved",
            .agent => "an agent snapshot wrote its commit",
            .pushed => "its commit is pushed",
            .unknown => "the local operation log has no snapshot of its commit",
        };
    }
};

fn judge(immutable: bool, evolog: []const u8, agent: []const u8) Verdict {
    if (immutable) return .pushed;
    var snapshots: usize = 0;
    var entries = std.mem.splitScalar(u8, evolog, '\n');
    while (entries.next()) |entry| {
        const space = std.mem.findScalarLast(u8, entry, ' ') orelse continue;
        if (!std.mem.eql(u8, entry[space + 1 ..], "true")) continue;
        snapshots += 1;
        const user = entry[0..space];
        if (std.mem.eql(u8, user[0 .. std.mem.findScalar(u8, user, '@') orelse user.len], agent)) return .agent;
    }

    return if (snapshots == 0) .unknown else .approved;
}

fn writeData(writer: *Io.Writer, data: comments.Data) Io.Writer.Error!void {
    try writer.writeAll(".{\n    .baseline = .{");
    for (data.baseline, 0..) |entry, index| {
        if (index == 0) try writer.writeAll("\n");
        try writer.print("        .{{ .path = \"{s}\", .lines = {d} }},\n", .{ entry.path, entry.lines });
        if (index + 1 == data.baseline.len) try writer.writeAll("    ");
    }

    try writer.writeAll("},\n    .approved = .{");
    for (data.approved, 0..) |entry, index| {
        if (index == 0) try writer.writeAll("\n");
        try writer.print("        .{{ .path = \"{s}\", .hash = 0x{x:0>16} }},\n", .{ entry.path, entry.hash });
        if (index + 1 == data.approved.len) try writer.writeAll("    ");
    }

    try writer.writeAll("},\n}\n");
}

fn jj(arena: Allocator, io: Io, args: []const []const u8) ![]const u8 {
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{"jj"}, args });
    const result = try std.process.run(arena, io, .{ .argv = argv });
    if (!result.term.success()) fatal("jj {s}: {s}", .{ args[0], result.stderr });
    return result.stdout;
}

fn verdictOf(arena: Allocator, io: Io, commit: []const u8, agent: []const u8) !Verdict {
    const immutable = try jj(arena, io, &.{ "log", "-r", commit, "--no-graph", "-T", "immutable" });
    const evolog = try jj(arena, io, &.{
        "evolog",
        "-r",
        commit,
        "--no-graph",
        "-T",
        "operation.user() ++ \" \" ++ operation.snapshot() ++ \"\\n\"",
    });
    return judge(std.mem.eql(u8, immutable, "true"), evolog, agent);
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(2);
}

const testing = std.testing;

test "a commit is approved only when it is not pushed and no agent snapshot wrote it" {
    const person =
        \\person@laptop false
        \\person@laptop true
        \\agent@laptop false
        \\
    ;
    try testing.expectEqual(Verdict.approved, judge(false, person, "agent"));
    try testing.expectEqual(Verdict.pushed, judge(true, person, "agent"));
    try testing.expectEqual(Verdict.agent, judge(false, "person@laptop true\nagent@laptop true\n", "agent"));
    try testing.expectEqual(Verdict.unknown, judge(false, "person@laptop false\n", "agent"));
    try testing.expectEqual(Verdict.unknown, judge(false, "", "agent"));
    try testing.expectEqual(Verdict.approved, judge(false, "agentsmith@laptop true\n", "agent"));
}

test "written data parses back to the same data" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data: comments.Data = .{
        .baseline = &.{ .{ .path = "a/b.zig", .lines = 3 }, .{ .path = "c.zig", .lines = 1 } },
        .approved = &.{.{ .path = "a/b.zig", .hash = 0xfedcba9876543210 }},
    };
    var out: Io.Writer.Allocating = .init(arena);
    try writeData(&out.writer, data);
    try testing.expectEqualStrings(
        \\.{
        \\    .baseline = .{
        \\        .{ .path = "a/b.zig", .lines = 3 },
        \\        .{ .path = "c.zig", .lines = 1 },
        \\    },
        \\    .approved = .{
        \\        .{ .path = "a/b.zig", .hash = 0xfedcba9876543210 },
        \\    },
        \\}
        \\
    , out.written());

    const text = try arena.dupeSentinel(u8, out.written(), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const parsed = try std.zon.parse.fromSlice(comments.Data, .{
        .gpa = arena,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
    });
    try testing.expectEqualDeep(data, parsed);
}

test "an empty list is written on one line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var out: Io.Writer.Allocating = .init(arena_state.allocator());
    try writeData(&out.writer, .{ .baseline = &.{.{ .path = "c.zig", .lines = 1 }} });
    try testing.expectEqualStrings(
        \\.{
        \\    .baseline = .{
        \\        .{ .path = "c.zig", .lines = 1 },
        \\    },
        \\    .approved = .{},
        \\}
        \\
    , out.written());
    out.clearRetainingCapacity();
    try writeData(&out.writer, .{});
    try testing.expectEqualStrings(".{\n    .baseline = .{},\n    .approved = .{},\n}\n", out.written());
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 2) fatal("usage: approve CONFIG", .{});
    const source = Io.Dir.cwd().readFileAllocOptions(io, argv[1], arena, .limited(1 << 20), .of(u8), 0) catch |err|
        fatal("{s}: {t}", .{ argv[1], err });
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromSlice(struct { comments: comments.Config }, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            diagnostics.log(argv[1]);
            std.process.exit(2);
        },
    };

    const settings = config.comments;
    const data = try comments.readData(arena, io, settings.data);
    var approved: std.ArrayList(comments.Approved) = .empty;
    try approved.appendSlice(arena, data.approved);
    var verdicts: std.StringHashMapUnmanaged(Verdict) = .empty;
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    for (try Source.all(arena, io, settings.root)) |file| {
        const counted = try comments.commentLines(arena, settings, data, file.path, file.ast);
        if (counted.len <= comments.allowed(data, file.path)) continue;
        const path = try arena.print("{s}/{s}", .{ settings.root, file.path });
        const template = "commit.commit_id() ++ \"\\n\"";
        const annotation = try jj(arena, io, &.{ "file", "annotate", "-T", template, path });
        var commits: std.ArrayList([]const u8) = .empty;
        var annotated = std.mem.splitScalar(u8, annotation, '\n');
        while (annotated.next()) |commit| try commits.append(arena, commit);
        for (counted) |line| {
            const commit = commits.items[line.number - 1];
            const entry = try verdicts.getOrPut(arena, commit);
            if (!entry.found_existing) entry.value_ptr.* = try verdictOf(arena, io, commit, settings.agent);
            const verdict = entry.value_ptr.*;
            if (verdict == .pushed) continue;
            if (verdict == .approved) try approved.append(arena, .{ .path = file.path, .hash = line.hash });
            try stdout.interface.print("{s}:{d}: {s}\n", .{ path, line.number, verdict.reason() });
        }
    }

    try stdout.interface.flush();
    if (approved.items.len == data.approved.len) return;
    var out: Io.Writer.Allocating = .init(arena);
    try writeData(&out.writer, .{ .baseline = data.baseline, .approved = approved.items });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = settings.data, .data = out.written() });
}
