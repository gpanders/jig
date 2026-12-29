const std = @import("std");

const cli = @import("../base/cli.zig");
const protocol = @import("../protocol/protocol.zig");
const runtime = @import("../runtime/runtime.zig");
const session_dirs = @import("../session/dirs.zig");
const helpers = @import("../testing.zig");
const streamOf = @import("child.zig").streamOf;

pub const FlagError = error{
    MissingModel,
    MissingLevel,
    UnknownLevel,
    MissingSession,
    MissingLogDir,
    MissingLua,
    UnknownArgument,
};

pub const Flags = struct {
    stdio: bool = false,
    model: ?[]const u8 = null,
    level: ?protocol.Level = null,
    session: Session = .new,
    no_init: bool = false,
    lua: ?[]const u8 = null,
    log_dir: ?[]const u8 = null,
    help: bool = false,

    pub const Session = union(enum) {
        new,
        none,
        last_used,
        id: []const u8,
    };
};

pub const usage =
    \\Usage:
    \\  jig [options]                  start a session in the working directory
    \\  jig serve [--stdio] [--session ID] [options]
    \\                                 run only the core
    \\  jig attach SESSION|unix://PATH|fd://N [options]
    \\                                 attach the TUI to a running or saved session
    \\  jig session SUBCOMMAND [options]
    \\                                 inspect and control live cores (see jig session --help)
    \\  jig auth login|logout PROVIDER|mcp:SERVER
    \\                                 store or remove credentials
    \\  jig docs [TOPIC...]            open the documentation in a browser
    \\  jig web [options]              serve the browser UI (see jig web --help)
    \\
    \\Options:
    \\  -c, --continue     resume the last session of the working directory
    \\  --no-session       keep no session file
    \\  --model NAME       start with the model NAME
    \\  --thinking LEVEL   off, low, medium, high or max
    \\  --no-init          do not run init.lua
    \\  -l, --lua FILE     run the Lua FILE after init.lua (jig serve only)
    \\  --log-dir DIR      write the log of each session to a file in DIR
    \\  -h, --help         print this help
    \\
;

pub const Command = enum { ui, serve };

pub fn parseFlags(args: []const []const u8) FlagError!Flags {
    var unknown: []const u8 = undefined;
    return parseFlagsNaming(args, .ui, &unknown);
}

const UiRaw = struct {
    model: ?[]const u8 = null,
    thinking: ?protocol.Level = null,
    @"continue": bool = false,
    no_session: bool = false,
    no_init: bool = false,
    log_dir: ?[]const u8 = null,

    pub const cli_spec = .{
        .flags = .{
            .@"continue" = .{ .short = 'c' },
        },
    };
};

const ServeRaw = struct {
    model: ?[]const u8 = null,
    thinking: ?protocol.Level = null,
    session: ?[]const u8 = null,
    @"continue": bool = false,
    no_session: bool = false,
    stdio: bool = false,
    no_init: bool = false,
    lua: ?[]const u8 = null,
    log_dir: ?[]const u8 = null,

    pub const cli_spec = .{
        .flags = .{
            .@"continue" = .{ .short = 'c' },
            .lua = .{ .short = 'l' },
        },
    };
};

pub fn parseFlagsNaming(args: []const []const u8, command: Command, unknown: *[]const u8) FlagError!Flags {
    const rest = if (args.len > 1) args[1..] else &.{};
    var diag: cli.Diagnostic = .{};
    return switch (command) {
        .ui => blk: {
            const parsed = cli.parse(UiRaw, rest, .{}, &diag) catch return mapFlagError(diag, unknown);
            if (parsed.help) break :blk .{ .help = true };
            const raw = parsed.options;
            break :blk .{
                .model = raw.model,
                .level = raw.thinking,
                .session = if (raw.no_session) .none else if (raw.@"continue") .last_used else .new,
                .no_init = raw.no_init,
                .log_dir = raw.log_dir,
            };
        },
        .serve => blk: {
            const parsed = cli.parse(ServeRaw, rest, .{}, &diag) catch return mapFlagError(diag, unknown);
            if (parsed.help) break :blk .{ .help = true };
            const raw = parsed.options;
            const sess: Flags.Session = if (raw.session) |id|
                .{ .id = id }
            else if (raw.no_session)
                .none
            else if (raw.@"continue")
                .last_used
            else
                .new;
            break :blk .{
                .stdio = raw.stdio,
                .model = raw.model,
                .level = raw.thinking,
                .session = sess,
                .no_init = raw.no_init,
                .lua = raw.lua,
                .log_dir = raw.log_dir,
            };
        },
    };
}

fn mapFlagError(diag: cli.Diagnostic, unknown: *[]const u8) FlagError {
    switch (diag.kind) {
        .missing_value => {
            if (std.mem.eql(u8, diag.field, "model")) return error.MissingModel;
            if (std.mem.eql(u8, diag.field, "thinking")) return error.MissingLevel;
            if (std.mem.eql(u8, diag.field, "session")) return error.MissingSession;
            if (std.mem.eql(u8, diag.field, "log_dir")) return error.MissingLogDir;
            if (std.mem.eql(u8, diag.field, "lua")) return error.MissingLua;
        },
        .invalid_value => {
            if (std.mem.eql(u8, diag.field, "thinking")) return error.UnknownLevel;
        },
        .unknown_flag, .unexpected_value => {
            unknown.* = diag.flag;
            return error.UnknownArgument;
        },
        .unexpected_arg, .missing_positional => {
            unknown.* = diag.value;
            return error.UnknownArgument;
        },
        .none => {},
    }
    unknown.* = if (diag.flag.len > 0) diag.flag else diag.value;
    return error.UnknownArgument;
}

pub fn explain(err: FlagError) []const u8 {
    return switch (err) {
        error.MissingModel => "--model needs a NAME",
        error.MissingLevel => "--thinking needs a LEVEL",
        error.UnknownLevel => "unknown thinking level; known levels: off, low, medium, high, max",
        error.MissingSession => "--session needs an ID",
        error.MissingLogDir => "--log-dir needs a DIR",
        error.MissingLua => "--lua needs a FILE",
        error.UnknownArgument => "unknown argument",
    };
}

pub const Selected = struct { model: []const u8, level: ?protocol.Level };

pub fn coreArgs(
    arena: std.mem.Allocator,
    exe: []const u8,
    args: []const []const u8,
    id: []const u8,
    selected: ?Selected,
) ![]const []const u8 {
    return argsOf(arena, &.{ exe, "serve", "--stdio" }, args, id, selected);
}

/// The arguments of a core that starts a new session, whichever session
/// `args` select.
pub fn newSessionArgs(
    arena: std.mem.Allocator,
    exe: []const u8,
    args: []const []const u8,
) ![]const []const u8 {
    return (try kept(arena, &.{ exe, "serve", "--stdio" }, args, true, false)).items;
}

pub fn uiArgs(
    arena: std.mem.Allocator,
    exe: []const u8,
    address: Attach.Address,
    args: []const []const u8,
) ![]const []const u8 {
    const text = switch (address) {
        .fd => |fd| try arena.print("fd://{d}", .{fd}),
        .unix => |path| try arena.print("unix://{s}", .{path}),
        .session => |id| id,
    };
    const start = .{ exe, "attach", text };
    return (try kept(arena, &start, args, true, true)).items;
}

/// `args` with `dir` in place of any `--log-dir` in them.
pub fn withLogDir(
    arena: std.mem.Allocator,
    args: []const []const u8,
    dir: []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        if (std.mem.startsWith(u8, args[index], "--log-dir=")) continue;
        if (std.mem.eql(u8, args[index], "--log-dir")) {
            index += 1;
            continue;
        }
        try out.append(arena, args[index]);
    }
    try out.appendSlice(arena, &.{ "--log-dir", dir });
    return out.items;
}

pub fn argsOf(
    arena: std.mem.Allocator,
    start: []const []const u8,
    args: []const []const u8,
    id: []const u8,
    selected: ?Selected,
) ![]const []const u8 {
    var out = try kept(arena, start, args, id.len > 0, selected != null);
    if (id.len > 0) {
        try out.appendSlice(arena, &.{ "--session", id });
    }
    if (selected) |selection| if (selection.model.len > 0) {
        try out.appendSlice(arena, &.{ "--model", selection.model });
        if (selection.level) |level| {
            try out.appendSlice(arena, &.{ "--thinking", @tagName(level) });
        }
    };
    return out.items;
}

fn kept(
    arena: std.mem.Allocator,
    start: []const []const u8,
    args: []const []const u8,
    drop_session: bool,
    drop_selection: bool,
) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, start);
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--stdio")) {
            continue;
        }
        const selection_flag = std.mem.eql(u8, arg, "--model") or std.mem.eql(u8, arg, "--thinking");
        const session_flag = std.mem.eql(u8, arg, "--session");
        const takes_value = selection_flag or session_flag or std.mem.eql(u8, arg, "--log-dir");
        if ((drop_selection and selection_flag) or (drop_session and session_flag)) {
            index += 1;
            continue;
        }
        if (drop_session and (std.mem.eql(u8, arg, "--continue") or std.mem.eql(u8, arg, "-c"))) {
            continue;
        }
        try out.append(arena, arg);
        if (takes_value and index + 1 < args.len) {
            index += 1;
            try out.append(arena, args[index]);
        }
    }
    return out;
}

pub const Attach = struct {
    address: Address,
    args: []const []const u8,

    pub const Address = union(enum) {
        fd: std.Io.File.Handle,
        unix: []const u8,
        session: []const u8,
    };

    pub const listen_timeout_ms = 10_000;

    pub fn connectUnixUntil(io: std.Io, path: []const u8, deadline: std.Io.Timestamp) !std.Io.net.Stream {
        const address = try runtime.unixAddress(path);
        while (true) {
            return address.connect(io) catch |err| switch (err) {
                error.FileNotFound, error.ConnectionRefused => {
                    if (std.Io.Clock.awake.now(io).compare(.gt, deadline)) return err;
                    try std.Io.sleep(io, .fromMilliseconds(20), .awake);
                    continue;
                },
                else => return err,
            };
        }
    }

    pub fn connect(self: Attach, io: std.Io) !std.Io.net.Stream {
        switch (self.address) {
            .fd => |fd| {
                if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0) {
                    return error.BadFileDescriptor;
                }
                return streamOf(fd);
            },
            .unix => |path| {
                const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(listen_timeout_ms));
                return connectUnixUntil(io, path, deadline);
            },
            .session => return error.UnknownAddress,
        }
    }
};

pub fn attachArgs(gpa: std.mem.Allocator, args: []const []const u8) !Attach {
    if (args.len < 3) return error.MissingAddress;
    const address = args[2];
    const rest = try gpa.alloc([]const u8, args.len - 2);
    errdefer gpa.free(rest);
    rest[0] = args[0];
    @memcpy(rest[1..], args[3..]);
    const unix = "unix://";
    if (std.mem.startsWith(u8, address, unix)) {
        const path = address[unix.len..];
        if (!std.Io.Dir.path.isAbsolute(path)) return error.UnknownAddress;
        return .{ .address = .{ .unix = path }, .args = rest };
    }
    const scheme = "fd://";
    if (std.mem.startsWith(u8, address, scheme)) {
        const body = address[scheme.len..];
        const fd = std.fmt.parseInt(u31, body, 10) catch return error.UnknownAddress;
        if (fd < 3) return error.UnknownAddress;
        return .{ .address = .{ .fd = fd }, .args = rest };
    }
    if (address.len == 0 or address[0] == '-' or std.mem.findScalar(u8, address, ':') != null) {
        return error.UnknownAddress;
    }
    if (!session_dirs.validSessionId(address)) return error.UnknownAddress;
    return .{ .address = .{ .session = address }, .args = rest };
}

test "a model flag without a name is reported" {
    try testing.expectError(error.MissingModel, parseFlags(&.{ "jig", "--model" }));
}

test "the thinking flag sets the level" {
    try testing.expectEqual(null, (try parseFlags(&.{ "jig", "--model", "fake" })).level);
    try testing.expectEqual(
        protocol.Level.max,
        (try parseFlags(&.{ "jig", "--thinking", "max", "--model", "fake" })).level.?,
    );
    try testing.expectEqual(
        protocol.Level.off,
        (try parseFlags(&.{ "jig", "--model", "fake", "--thinking", "off" })).level.?,
    );
}

test "a thinking flag without a level or with an unknown level is reported" {
    try testing.expectError(error.MissingLevel, parseFlags(&.{ "jig", "--model", "fake", "--thinking" }));
    try testing.expectError(error.UnknownLevel, parseFlags(&.{ "jig", "--model", "fake", "--thinking", "extreme" }));
}

test "the stdio flag gives jig serve a client, anywhere among the flags" {
    var unknown: []const u8 = "";
    try testing.expect(!(try parseFlagsNaming(&.{ "jig", "--model", "fake" }, .serve, &unknown)).stdio);
    try testing.expect((try parseFlagsNaming(&.{ "jig", "--stdio", "--model", "fake" }, .serve, &unknown)).stdio);
    try testing.expect((try parseFlagsNaming(&.{ "jig", "--model", "fake", "--stdio" }, .serve, &unknown)).stdio);
    try testing.expectError(error.UnknownArgument, parseFlagsNaming(&.{ "jig", "--stdio" }, .ui, &unknown));
    try testing.expectEqualStrings("--stdio", unknown);
}

test "the session flags pick a new session, none, the one used last or one by its id" {
    try testing.expectEqual(Flags.Session.new, (try parseFlags(&.{"jig"})).session);
    try testing.expectEqual(Flags.Session.none, (try parseFlags(&.{ "jig", "--no-session" })).session);
    try testing.expectEqual(Flags.Session.last_used, (try parseFlags(&.{ "jig", "--continue" })).session);
    var unknown: []const u8 = "";
    try testing.expectError(error.UnknownArgument, parseFlagsNaming(&.{ "jig", "--session", "abc" }, .ui, &unknown));
    try testing.expectEqualStrings("--session", unknown);
    const serve_flags = try parseFlagsNaming(&.{ "jig", "--session", "abc" }, .serve, &unknown);
    try testing.expectEqualStrings("abc", serve_flags.session.id);
    try testing.expectError(error.MissingSession, parseFlagsNaming(&.{ "jig", "--session" }, .serve, &unknown));
    try testing.expectEqual(null, (try parseFlags(&.{"jig"})).model);
    try testing.expectEqual(null, (try parseFlags(&.{"jig"})).level);
}

test "--log-dir selects the directory of the session logs" {
    try testing.expectEqual(null, (try parseFlags(&.{"jig"})).log_dir);
    try testing.expectEqualStrings("logs", (try parseFlags(&.{ "jig", "--log-dir", "logs" })).log_dir.?);
    try testing.expectError(error.MissingLogDir, parseFlags(&.{ "jig", "--log-dir" }));
}

test "withLogDir replaces the log directory of the arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const once = try withLogDir(arena, &.{ "jig", "--log-dir", "logs", "--no-init" }, "/logs");
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "jig", "--no-init", "--log-dir", "/logs" }), once);
    try testing.expectEqualDeep(once, try withLogDir(arena, once, "/logs"));
    try testing.expectEqualDeep(once, try withLogDir(arena, &.{ "jig", "--log-dir=logs", "--no-init" }, "/logs"));
}

test "--no-init skips init.lua" {
    try testing.expect(!(try parseFlags(&.{"jig"})).no_init);
    try testing.expect((try parseFlags(&.{ "jig", "--no-init" })).no_init);
}

test "-c is a short form of --continue" {
    try testing.expectEqual(Flags.Session.last_used, (try parseFlags(&.{ "jig", "-c" })).session);
}

test "jig attach takes the address of a core and the flags of jig" {
    const attach = try attachArgs(testing.allocator, &.{ "jig", "attach", "fd://3", "--no-init" });
    defer testing.allocator.free(attach.args);
    try testing.expectEqual(3, attach.address.fd);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "jig", "--no-init" }), attach.args);
    const socket = try attachArgs(testing.allocator, &.{ "jig", "attach", "unix:///tmp/sock" });
    defer testing.allocator.free(socket.args);
    try testing.expectEqualStrings("/tmp/sock", socket.address.unix);
    const session = try attachArgs(testing.allocator, &.{ "jig", "attach", "20261124T140607-e3b1d764", "--no-init" });
    defer testing.allocator.free(session.args);
    try testing.expectEqualStrings("20261124T140607-e3b1d764", session.address.session);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "jig", "--no-init" }), session.args);
    try testing.expectError(error.MissingAddress, attachArgs(testing.allocator, &.{ "jig", "attach" }));
    for ([_][]const u8{
        "fd://",
        "fd://x",
        "fd://-1",
        "fd://2",
        "fd://3?",
        "fd://3?pid=",
        "fd://3?pid=77",
        "fd://3?pid=x",
        "fd://3?uid=7",
        "/tmp/sock",
        "unix://",
        "unix://sock",
        "localhost:7000",
        "tcp://localhost:7000",
        "../bad",
        "-flag",
    }) |address| {
        try testing.expectError(error.UnknownAddress, attachArgs(testing.allocator, &.{ "jig", "attach", address }));
    }
}

test "an argument that jig does not know is an error that names it" {
    var unknown: []const u8 = "";
    try testing.expectError(
        error.UnknownArgument,
        parseFlagsNaming(&.{ "jig", "--model", "fake", "-x", "--continue" }, .ui, &unknown),
    );
    try testing.expectEqualStrings("-x", unknown);
    try testing.expectError(error.UnknownArgument, parseFlagsNaming(&.{ "jig", "--contineu" }, .ui, &unknown));
    try testing.expectEqualStrings("--contineu", unknown);
    try testing.expectError(error.UnknownArgument, parseFlagsNaming(&.{ "jig", "prompt" }, .ui, &unknown));
    try testing.expectEqualStrings("prompt", unknown);
    try testing.expectEqualStrings("-x", (try parseFlags(&.{ "jig", "--model", "-x" })).model.?);
}

test "kept preserves value tokens of --log-dir even when they look like dropped flags" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const got = try kept(arena, &.{"jig"}, &.{ "jig", "--log-dir", "--stdio", "-c", "--model", "m" }, true, true);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "jig", "--log-dir", "--stdio" }), got.items);
}

test "initial core gets UI flags while restarted core resumes session and selection" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = [_][]const u8{
        "jig",
        "--model",
        "fake",
        "--continue",
        "--thinking",
        "high",
        "--session",
        "old",
        "--no-session",
    };

    const first = try coreArgs(arena, "/bin/jig", &args, "", null);
    try testing.expectEqualStrings(
        "/bin/jig serve --stdio --model fake --continue --thinking high --session old --no-session",
        try std.mem.join(arena, " ", first),
    );

    const new_session = try newSessionArgs(arena, "/bin/jig", &args);
    try testing.expectEqualStrings(
        "/bin/jig serve --stdio --model fake --thinking high --no-session",
        try std.mem.join(arena, " ", new_session),
    );

    const from_core = try coreArgs(
        arena,
        "/bin/jig",
        &.{ "/bin/jig", "--stdio", "--session", "old", "--model", "fake" },
        "new",
        .{ .model = "kimi", .level = .low },
    );
    try testing.expectEqualStrings(
        "/bin/jig serve --stdio --session new --model kimi --thinking low",
        try std.mem.join(arena, " ", from_core),
    );

    const next = try coreArgs(arena, "/bin/jig", &args, "new", .{ .model = "plain", .level = null });
    try testing.expectEqualStrings(
        "/bin/jig serve --stdio --no-session --session new --model plain",
        try std.mem.join(arena, " ", next),
    );

    const no_session = try coreArgs(
        arena,
        "/bin/jig",
        &.{ "jig", "--no-session", "--model", "fake", "-c" },
        "",
        .{ .model = "kimi", .level = .max },
    );
    try testing.expectEqualStrings(
        "/bin/jig serve --stdio --no-session -c --model kimi --thinking max",
        try std.mem.join(arena, " ", no_session),
    );

    const none = try coreArgs(arena, "/bin/jig", &args, "new", .{ .model = "", .level = null });
    try testing.expectEqualStrings(
        "/bin/jig serve --stdio --no-session --session new",
        try std.mem.join(arena, " ", none),
    );

    const ui = try uiArgs(arena, "/bin/jig", .{ .fd = 5 }, &args);
    try testing.expectEqualStrings("/bin/jig attach fd://5 --no-session", try std.mem.join(arena, " ", ui));
    const socket = try uiArgs(arena, "/bin/jig", .{ .unix = "/run/sock" }, &args);
    try testing.expectEqualStrings(
        "/bin/jig attach unix:///run/sock --no-session",
        try std.mem.join(arena, " ", socket),
    );
}

test "jig --help prints the usage and an unknown flag fails" {
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const env = try tmp.env(arena);
    const exe = try helpers.builtJig(arena, testing.io);

    for ([_][]const []const u8{
        &.{ exe, "--help" },
        &.{ exe, "-h" },
        &.{ exe, "serve", "--help" },
        &.{ exe, "--model", "fake", "--help" },
    }) |argv| {
        const result = try std.process.run(arena, testing.io, .{ .argv = argv, .environ_map = &env });
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try testing.expectStringStartsWith(result.stdout, "Usage:");
        try testing.expectEqualStrings("", result.stderr);
    }

    const result = try std.process.run(arena, testing.io, .{ .argv = &.{ exe, "--bogus" }, .environ_map = &env });
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    try testing.expect(std.mem.find(u8, result.stderr, "unknown argument: --bogus") != null);
    try testing.expect(std.mem.find(u8, result.stderr, "jig --help") != null);
}

const testing = std.testing;
