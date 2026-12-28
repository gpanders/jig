//! Checks that the documented commands and web endpoints exist.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const cli = @import("../base/cli.zig");
const web = @import("../web/web.zig");
const flags = @import("flags.zig");
const session_cmd = @import("session_cmd.zig");

const fence = "```";

/// Appends each `jig` command in the Markdown `text`: the code spans and the
/// lines of code blocks that start with `jig`.
fn commandsIn(arena: Allocator, text: []const u8, found: *std.ArrayList([]const u8)) !void {
    var in_block = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (std.mem.startsWith(u8, line, fence)) {
            in_block = !in_block;
        } else if (in_block) {
            if (isCommand(line)) try found.append(arena, line);
        } else {
            var spans = std.mem.splitScalar(u8, line, '`');
            _ = spans.next();
            while (spans.next()) |span| : (_ = spans.next()) {
                if (isCommand(span)) try found.append(arena, span);
            }
        }
    }
}

fn isCommand(text: []const u8) bool {
    return std.mem.eql(u8, text, "jig") or std.mem.startsWith(u8, text, "jig ");
}

/// Why jig rejects the documented `command`, or null when it accepts it.
fn problem(arena: Allocator, command: []const u8) !?[]const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeAny(u8, command, " \t");
    while (words.next()) |word| {
        if (word[0] == '#' or word[0] == '|' or std.mem.eql(u8, word, "\\")) break;
        if (word[0] == '[') continue;
        try args.append(arena, word);
    }
    const all = args.items;
    if (all.len < 2) return null;

    const known = std.meta.stringToEnum(enum { serve, attach, session, auth, docs, web }, all[1]) orelse
        return checkFlags(all, .ui);
    return switch (known) {
        .serve => checkFlags(all[1..], .serve),
        .attach => checkFlags(all[@min(all.len, 2)..], .ui),
        .session => sessionProblem(arena, all[2..]),
        .web => webProblem(arena, all[2..]),
        .docs => docsProblem(arena, all[2..]),
        .auth => authProblem(all[2..]),
    };
}

/// The name of `err`, or null when a placeholder in `args` can cause it.
fn valueProblem(args: []const []const u8, err: anyerror) ?[]const u8 {
    for (args) |arg| if (std.mem.findAny(u8, arg, "<$") != null) return null;
    return @errorName(err);
}

fn checkFlags(args: []const []const u8, command: flags.Command) ?[]const u8 {
    var unknown: []const u8 = "";
    _ = flags.parseFlagsNaming(args, command, &unknown) catch |err| switch (err) {
        error.UnknownArgument => return unknown,
        else => return valueProblem(args, err),
    };
    return null;
}

fn webProblem(arena: Allocator, args: []const []const u8) ?[]const u8 {
    var unknown: []const u8 = "";
    _ = web.parseArgs(arena, args, &unknown) catch |err| switch (err) {
        error.UnknownFlag => return unknown,
        else => return valueProblem(args, err),
    };
    return null;
}

fn docsProblem(arena: Allocator, args: []const []const u8) ?[]const u8 {
    var unknown: []const u8 = "";
    _ = web.parseDocsArgs(arena, args, &unknown) catch |err| switch (err) {
        error.UnknownFlag => return unknown,
        else => return valueProblem(args, err),
    };
    return null;
}

fn authProblem(args: []const []const u8) ?[]const u8 {
    if (args.len == 0) return null;
    if (!std.mem.startsWith(u8, args[0], "login") and !std.mem.startsWith(u8, args[0], "logout")) return args[0];
    return if (args.len > 2) args[2] else null;
}

fn sessionProblem(arena: Allocator, args: []const []const u8) !?[]const u8 {
    if (args.len == 0 or args[0][0] == '<') return null;
    const help = try sessionHelp(arena, args[0]) orelse return args[0];
    for (args[1..]) |arg| {
        if (!std.mem.startsWith(u8, arg, "--") or cli.isHelp(arg)) continue;
        if (!hasWord(help, arg)) return arg;
    }
    return null;
}

/// The help of a `jig session` subcommand, or null when it does not exist.
fn sessionHelp(arena: Allocator, subcommand: []const u8) !?[]const u8 {
    var env: std.process.Environ.Map = .init(arena);
    var stdin: Io.Reader = .fixed("");
    var stdout: Io.Writer.Allocating = .init(arena);
    var stderr: Io.Writer.Allocating = .init(arena);
    var ctx: session_cmd.Context = .{
        .gpa = arena,
        .arena = arena,
        .io = .failing,
        .env = &env,
        .cwd = ".",
        .stdin = &stdin,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
        .exe_override = null,
    };
    const code = try session_cmd.run(&ctx, &.{ subcommand, "--help" });
    return if (code == session_cmd.exit_ok) stdout.written() else null;
}

fn hasWord(text: []const u8, word: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, text, " \n,[]|");
    while (words.next()) |found| {
        if (std.mem.eql(u8, found, word)) return true;
    }
    return false;
}

test "a documented command with an unknown option or subcommand is reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "jig --session <id>", "--session" },
        .{ "jig serve --session <id> --nope", "--nope" },
        .{ "jig attach <id> --session x", "--session" },
        .{ "jig web --session x", "--session" },
        .{ "jig session list", "list" },
        .{ "jig session send \"$id\" --interupt", "--interupt" },
        .{ "jig session send \"$id\" \"hi\" --wait --timeout 5", null },
        .{ "jig web -- --model fake", null },
        .{ "jig --thinking nope", "UnknownLevel" },
        .{ "jig --thinking <level>", null },
        .{ "jig docs --nope", "--nope" },
        .{ "jig auth dance openai", "dance" },
        .{ "jig auth login openai extra", "extra" },
        .{ "jig auth login", null },
    };
    for (cases) |case| {
        const command, const expected = case;
        try testing.expectEqualDeep(expected, try problem(arena, command));
    }
}

test "docs/web.md lists the endpoints of the web server" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = try Io.Dir.cwd().readFileAlloc(testing.io, "docs/web.md", arena, .limited(1 << 20));
    for (web.routes) |route| {
        const row = try arena.print("| `{t} {s}` |", .{ route.method, route.path });
        errdefer std.debug.print("docs/web.md does not list {t} {s}\n", .{ route.method, route.path });
        try testing.expect(std.mem.find(u8, page, row) != null);
    }
    var lines = std.mem.splitScalar(u8, page, '\n');
    while (lines.next()) |line| {
        const row = std.mem.cutPrefix(u8, line, "| `") orelse continue;
        const endpoint, _ = std.mem.cutScalar(u8, row, '`') orelse continue;
        const method, const path = std.mem.cutScalar(u8, endpoint, ' ') orelse continue;
        if (std.meta.stringToEnum(std.http.Method, method) == null or std.mem.eql(u8, path, "/doc/PATH")) continue;
        errdefer std.debug.print("the web server has no endpoint {s}\n", .{endpoint});
        for (web.routes) |route| {
            if (std.mem.eql(u8, @tagName(route.method), method) and std.mem.eql(u8, route.path, path)) break;
        } else return error.TestUnexpectedResult;
    }
}

test "jig accepts the commands and options in the documentation" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var wrong: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for ([_][]const u8{ "README.md", "examples/README.md", "examples/web/README.md" }) |path| {
        try checkFile(arena, io, Io.Dir.cwd(), path, &count, &wrong);
    }
    for ([_][]const u8{ "docs", "site/content" }) |root| {
        var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
            try checkFile(arena, io, dir, entry.name, &count, &wrong);
        }
    }
    try testing.expectEqualStrings("", wrong.items);
    try testing.expect(count > 50);
}

fn checkFile(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    count: *usize,
    wrong: *std.ArrayList(u8),
) !void {
    var commands: std.ArrayList([]const u8) = .empty;
    try commandsIn(arena, try dir.readFileAlloc(io, path, arena, .limited(1 << 20)), &commands);
    count.* += commands.items.len;
    for (commands.items) |command| {
        const unknown = try problem(arena, command) orelse continue;
        try wrong.print(arena, "{s}: `{s}`: jig does not accept {s}\n", .{ path, command, unknown });
    }
}
