const std = @import("std");

const agent = @import("agent.zig");
const Child = @import("child.zig").Child;
const models = @import("models.zig");
const Provider = @import("provider.zig").Provider;
const protocol = @import("protocol.zig");
const providers = @import("providers.zig");
const remote = @import("remote.zig");
const sessions = @import("session.zig");
const tui = @import("tui.zig");
const vaxis = @import("vaxis");

/// Restores the terminal before the default panic output when the program panics.
pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(message: []const u8, ret_addr: ?usize) noreturn {
    vaxis.recover();
    std.debug.defaultPanic(message, ret_addr);
}

pub const FlagError = error{ MissingModel, MissingLevel, UnknownLevel, MissingSession, UnknownArgument };
pub const ConfigError = FlagError || error{ UnknownModel, MissingAccountId, MissingApiToken };

pub const default_model = "deepseek-v4.1-flash";

/// What the command line asks for.
pub const Flags = struct {
    /// Be a core for the UI that started this process: requests arrive on
    /// the standard input and messages leave on the standard output.
    embed: bool = false,
    model: ?[]const u8 = null,
    level: ?models.Level = null,
    session: Session = .new,
    /// The id of the `restart` request that started this core. The core
    /// answers it.
    restarted: ?protocol.RequestId = null,

    pub const Session = union(enum) {
        /// Start a session with a new file.
        new,
        /// Keep no session file.
        none,
        /// Go on with the session of the working directory that was used last.
        last_used,
        /// Go on with the session that has this id.
        id: []const u8,
    };
};

pub fn parseFlags(args: []const []const u8) FlagError!Flags {
    var unknown: []const u8 = undefined;
    return parseFlagsNaming(args, &unknown);
}

/// With `error.UnknownArgument`, `unknown` is the argument.
pub fn parseFlagsNaming(args: []const []const u8, unknown: *[]const u8) FlagError!Flags {
    var flags: Flags = .{};
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const value: ?[]const u8 = if (index + 1 < args.len) args[index + 1] else null;
        if (std.mem.eql(u8, arg, "--model")) {
            flags.model = value orelse return error.MissingModel;
            index += 1;
        } else if (std.mem.eql(u8, arg, "--thinking")) {
            flags.level = std.meta.stringToEnum(models.Level, value orelse return error.MissingLevel) orelse return error.UnknownLevel;
            index += 1;
        } else if (std.mem.eql(u8, arg, "--session")) {
            flags.session = .{ .id = value orelse return error.MissingSession };
            index += 1;
        } else if (std.mem.eql(u8, arg, "--continue") or std.mem.eql(u8, arg, "-c")) {
            flags.session = .last_used;
        } else if (std.mem.eql(u8, arg, "--no-session")) {
            flags.session = .none;
        } else if (std.mem.eql(u8, arg, "--embed")) {
            flags.embed = true;
        } else if (std.mem.eql(u8, arg, "--restarted")) {
            // Only a core gives this flag to the core after it, so a bad value is ignored.
            flags.restarted = std.fmt.parseInt(protocol.RequestId, value orelse "", 10) catch null;
            index += 1;
        } else {
            unknown.* = arg;
            return error.UnknownArgument;
        }
    }
    return flags;
}

/// The model with this name and how to reach it, from the environment.
pub fn resolve(name: []const u8, level: models.Level, env: std.process.Environ.Map) ConfigError!Config {
    const model = models.find(name) orelse return error.UnknownModel;
    return .{ .model = model, .level = level, .access = switch (model.provider) {
        .fake => .fake,
        .workers_ai => .{ .workers_ai = .{
            .account_id = env.get("CLOUDFLARE_ACCOUNT_ID") orelse return error.MissingAccountId,
            .token = env.get("CLOUDFLARE_API_TOKEN") orelse env.get("CLOUDFLARE_AUTH_TOKEN") orelse return error.MissingApiToken,
        } },
    } };
}

/// The model that the command line asks for and how to reach it, for a
/// session that starts new.
pub fn configure(args: []const []const u8, env: std.process.Environ.Map) ConfigError!Config {
    const flags = try parseFlags(args);
    return resolve(flags.model orelse default_model, flags.level orelse models.default_level, env);
}

fn explain(err: ConfigError) []const u8 {
    return switch (err) {
        error.MissingModel => "--model needs a NAME",
        error.UnknownModel => "unknown model; known models: " ++ models.names,
        error.MissingLevel => "--thinking needs a LEVEL",
        error.UnknownLevel => "unknown thinking level; known levels: off, low, medium, high, max",
        error.MissingSession => "--session needs an ID",
        error.UnknownArgument => "unknown argument",
        error.MissingAccountId => "CLOUDFLARE_ACCOUNT_ID is not set",
        error.MissingApiToken => "CLOUDFLARE_API_TOKEN (or CLOUDFLARE_AUTH_TOKEN) is not set",
    };
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format ++ "\n", args);
    std.process.exit(1);
}

/// The arguments of a core, from the arguments of the UI or of the core
/// before it. With an `id`, the new core goes on with that session, and the
/// session knows the model and the level, so the flags for these are left
/// out. With an empty `id` the model and session flags stay.
pub fn coreArgs(arena: std.mem.Allocator, exe: []const u8, args: []const []const u8, id: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, &.{ exe, "--embed" });
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--embed")) {
            continue;
        }
        if (std.mem.eql(u8, arg, "--restarted")) {
            index += 1;
            continue;
        }
        if (id.len > 0) {
            if (std.mem.eql(u8, arg, "--model") or std.mem.eql(u8, arg, "--thinking") or std.mem.eql(u8, arg, "--session")) {
                index += 1;
                continue;
            }
            if (std.mem.eql(u8, arg, "--continue") or std.mem.eql(u8, arg, "-c")) {
                continue;
            }
        }
        try out.append(arena, arg);
    }
    if (id.len > 0) {
        try out.appendSlice(arena, &.{ "--session", id });
    }
    return out.items;
}

pub const Config = struct {
    model: *const models.Entry,
    /// The reasoning level the user asked for. The model may not support it.
    level: models.Level,
    /// What the provider of the model needs.
    access: union(models.Provider) {
        workers_ai: struct { account_id: []const u8, token: []const u8 },
        fake,
    },
};

pub const system_prompt =
    \\You are a coding assistant running in a terminal harness. Use the tools to
    \\read, write and edit files and to run commands. Read a file before you edit
    \\it. Paths are relative to the working directory. bash needs cwd and timeout.
    \\Be concise.
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_length = try std.process.currentPath(io, &cwd_buffer);
    const cwd = cwd_buffer[0..cwd_length];

    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const args = try arena.alloc([]const u8, argv.len);
    for (args, argv) |*arg, given| arg.* = given;
    var unknown: []const u8 = undefined;
    const flags = parseFlagsNaming(args, &unknown) catch |err| switch (err) {
        error.UnknownArgument => fail("unknown argument: {s}", .{unknown}),
        else => fail("{s}", .{explain(err)}),
    };

    if (!flags.embed) {
        // An error shows here, before the screen changes. The model of an
        // earlier session is known only to the core.
        if (flags.session == .new or flags.session == .none) {
            _ = configure(args, init.environ_map.*) catch |err| fail("{s}", .{explain(err)});
        }
        if (try runUi(init, args)) |failure| {
            fail("the core did not start{s}{s}", .{ if (failure.len == 0) "" else ": ", failure });
        }
        return;
    }

    var journal: sessions.Journal = undefined;
    var earlier: ?sessions.Loaded = null;
    var new_id: [sessions.id_len]u8 = undefined;
    var session_id: []const u8 = "";
    if (flags.session != .none) {
        const root = sessions.root(arena, init.environ_map) catch |err| fail("cannot find the directory for sessions: {t}", .{err});
        const dir = sessions.openDir(io, root, cwd) catch |err| fail("cannot open the directory for sessions below {s}: {t}", .{ root, err });
        defer dir.close(io);
        const wanted: ?[]const u8 = switch (flags.session) {
            .none => unreachable,
            .new => null,
            .id => |id| id,
            .last_used => id: {
                const last = sessions.lastUsed(io, dir) catch |err| fail("cannot read the sessions of this directory: {t}", .{err});
                new_id = last orelse fail("this directory has no session to continue", .{});
                break :id &new_id;
            },
        };
        if (wanted) |id| {
            earlier = journal.open(gpa, io, dir, id, &models.entries) catch |err| fail("cannot continue session {s}: {t}", .{ id, err });
            session_id = try arena.dupe(u8, id);
        } else {
            new_id = sessions.newId(io);
            journal.create(io, dir, &new_id, cwd) catch |err| fail("cannot start a session file: {t}", .{err});
            session_id = &new_id;
        }
    }
    defer if (flags.session != .none) journal.close();

    // A flag wins over the session, and the session wins over the default.
    var name: []const u8 = default_model;
    var level = models.default_level;
    if (earlier) |loaded| {
        if (loaded.selection) |selection| {
            level = selection.level;
            if (models.find(selection.model)) |entry| {
                name = entry.name;
            } else {
                std.debug.print("the model {s} of the session is not known; using {s}\n", .{ selection.model, default_model });
            }
            gpa.free(selection.model);
        }
        gpa.free(loaded.id);
    }
    const config = resolve(flags.model orelse name, flags.level orelse level, init.environ_map.*) catch |err| {
        if (earlier) |loaded| {
            for (loaded.history) |message| message.deinit(gpa);
            gpa.free(loaded.history);
        }
        fail("{s}", .{explain(err)});
    };

    const prompt = try std.fmt.allocPrint(gpa, "{s}Working directory: {s}", .{ system_prompt, cwd });
    defer gpa.free(prompt);

    var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const exe = exe_buffer[0..try std.process.executablePath(io, &exe_buffer)];
    var replacer: Replacer = .{ .io = io, .args = try coreArgs(arena, exe, args, session_id) };

    const core: Core = .{
        .restart = replacer.hook(),
        .restarted = flags.restarted,
        .config = config,
        .cwd = cwd,
        .system = prompt,
        .session_id = session_id,
        .journal = if (flags.session != .none) &journal else null,
        .history = if (earlier) |loaded| loaded.history else &.{},
        .usage = if (earlier) |loaded| loaded.usage else .{},
        .cost = if (earlier) |loaded| loaded.cost else 0,
    };
    switch (config.access) {
        .workers_ai => |workers_ai| {
            const url = try std.fmt.allocPrint(gpa, "https://api.cloudflare.com/client/v4/accounts/{s}/ai/v1/chat/completions", .{workers_ai.account_id});
            defer gpa.free(url);
            // Requests with the same id reach the instance that holds the
            // prompt cache, also after a core went on with the session.
            var random_bytes: [16]u8 = undefined;
            io.random(&random_bytes);
            const random_id = std.fmt.bytesToHex(random_bytes, .lower);
            var client: providers.chat_completions.ChatCompletions = try .init(gpa, io, .{
                .url = url,
                .token = workers_ai.token,
                .headers = &.{.{ .name = "x-session-affinity", .value = if (session_id.len > 0) session_id else &random_id }},
            });
            defer client.deinit();
            try runCore(init, core, client.asProvider());
        },
        .fake => {
            var fake: providers.fake.Fake = .{ .io = io, .cwd = cwd };
            try runCore(init, core, fake.asProvider());
        },
    }
}

/// Puts the program at the path of this executable in the place of this
/// process. The standard streams stay open, so the new core reads what the
/// UI sends next.
const Replacer = struct {
    io: std.Io,
    /// The arguments of the new core, without the id of the request.
    args: []const []const u8,

    fn hook(self: *Replacer) agent.Agent.Restart {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: *anyopaque, id: protocol.RequestId) anyerror {
        const self: *Replacer = @ptrCast(@alignCast(ctx));
        var argv_buffer: [64][]const u8 = undefined;
        if (self.args.len + 2 > argv_buffer.len) {
            return error.TooManyArguments;
        }
        var id_buffer: [16]u8 = undefined;
        @memcpy(argv_buffer[0..self.args.len], self.args);
        argv_buffer[self.args.len] = "--restarted";
        argv_buffer[self.args.len + 1] = std.fmt.bufPrint(&id_buffer, "{d}", .{id}) catch unreachable;
        return std.process.replace(self.io, .{ .argv = argv_buffer[0 .. self.args.len + 2] });
    }
};

/// What a core starts with.
const Core = struct {
    restart: agent.Agent.Restart,
    restarted: ?protocol.RequestId,
    config: Config,
    cwd: []const u8,
    system: []const u8,
    session_id: []const u8,
    journal: ?*sessions.Journal,
    history: []@import("provider.zig").Message,
    usage: @import("provider.zig").Usage,
    cost: ?f64,
};

/// Serves the UI on the other side of the standard streams until the input ends.
fn runCore(init: std.process.Init, options: Core, provider: Provider) !void {
    const io = init.io;
    // Only the models of this provider can be selected.
    var table: agent.Agent.Providers = .initFill(null);
    table.set(options.config.model.provider, provider);
    const core = try agent.Agent.init(init.gpa, io, .{
        .environ = init.minimal.environ,
        .providers = table,
        .system_prompt = options.system,
        .model = models.indexOf(&models.entries, options.config.model.name).?,
        .level = options.config.level,
        .cwd = options.cwd,
        .session_id = options.session_id,
        .journal = options.journal,
        .history = options.history,
        .usage = options.usage,
        .cost = options.cost,
        .restart = options.restart,
    });
    defer core.deinit();

    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;
    var log_buffer: [256]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(io, &in_buffer);
    var out = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    var log = std.Io.File.stderr().writerStreaming(io, &log_buffer);
    var end: remote.CoreEnd = .{ .gpa = init.gpa, .out = &out.interface, .log = &log.interface };

    try core.start();
    defer core.stop();

    // The UI waits for this before it sends its next request.
    if (options.restarted) |id| {
        _ = end.sink().send(.{ .response = .{ .id = id, .result = .ok } });
    }
    try end.serve(&in.interface, core.sink());
}

/// Runs the TUI with this executable as its core in a child process, and
/// starts a new core when one ends. Returns null when the user quit, or what
/// a core that could not start last wrote. The terminal is free again when
/// it returns.
fn runUi(init: std.process.Init, args: []const []const u8) !?[]const u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const exe = exe_buffer[0..try std.process.executablePath(io, &exe_buffer)];
    var core_args = try coreArgs(arena, exe, args, "");

    const ui = try tui.Tui.init(gpa, io);
    defer ui.deinit();

    try ui.open(init.environ_map);
    defer ui.close();

    while (true) {
        const started = std.Io.Timestamp.now(io, .awake);
        const child = try Child.start(gpa, io, core_args, null, ui.sink(), ui.endSink());
        defer child.stop();
        const outcome = ui.run(child.sink()) catch |err| switch (err) {
            error.IncompatibleCore => return "the core has another protocol version than this UI; start jig again",
            else => |other| return other,
        };
        switch (outcome) {
            .quit => return null,
            // A core that ends this soon would end again, without end.
            .core_ended => {
                if (started.untilNow(io, .awake).nanoseconds < 2 * std.time.ns_per_s) {
                    return try arena.dupe(u8, child.lastOutput());
                }
                // The new core goes on with the session of the one that ended.
                if (ui.session) |session| {
                    core_args = try coreArgs(arena, exe, args, session.id);
                }
            },
            .core_failed => return try arena.dupe(u8, child.lastOutput()),
        }
    }
}

test {
    _ = @import("abort.zig");
    _ = @import("agent.zig");
    _ = @import("child.zig");
    _ = @import("content.zig");
    _ = @import("editor.zig");
    _ = @import("models.zig");
    _ = @import("protocol.zig");
    _ = @import("provider.zig");
    _ = @import("remote.zig");
    _ = @import("session.zig");
    _ = @import("providers.zig");
    _ = @import("testing.zig");
    _ = @import("tools.zig");
    _ = @import("transcript.zig");
    _ = @import("tui.zig");
    _ = @import("view/block.zig");
    _ = @import("view/chrome.zig");
    _ = @import("view/footer.zig");
    _ = @import("view/prompt.zig");
    _ = @import("view/root.zig");
    _ = @import("view/testing.zig");
    _ = @import("view/tool.zig");
    _ = @import("view/transcript.zig");
    _ = @import("wire.zig");
}

const testing = std.testing;
const tools = @import("tools.zig");
const Watchdog = @import("testing.zig").Watchdog;
const Fixture = @import("view/testing.zig").Fixture;

fn environment(gpa: std.mem.Allocator, entries: []const [2][]const u8) !std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(gpa);
    for (entries) |entry| try map.put(entry[0], entry[1]);
    return map;
}

test "a model flag without a name is reported" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    try testing.expectError(error.MissingModel, configure(&.{ "jig", "--model" }, map));
}

test "an unknown model is reported" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    try testing.expectError(error.UnknownModel, configure(&.{ "jig", "--model", "gpt" }, map));
}

test "the thinking flag sets the level, and medium is the default" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    try testing.expectEqual(models.Level.medium, (try configure(&.{ "jig", "--model", "fake" }, map)).level);
    try testing.expectEqual(models.Level.max, (try configure(&.{ "jig", "--thinking", "max", "--model", "fake" }, map)).level);
    try testing.expectEqual(models.Level.off, (try configure(&.{ "jig", "--model", "fake", "--thinking", "off" }, map)).level);
}

test "a thinking flag without a level or with an unknown level is reported" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    try testing.expectError(error.MissingLevel, configure(&.{ "jig", "--model", "fake", "--thinking" }, map));
    try testing.expectError(error.UnknownLevel, configure(&.{ "jig", "--model", "fake", "--thinking", "extreme" }, map));
}

test "the embed flag asks for a core, anywhere among the flags" {
    try testing.expect(!(try parseFlags(&.{ "jig", "--model", "fake" })).embed);
    try testing.expect((try parseFlags(&.{ "jig", "--embed", "--model", "fake" })).embed);
    try testing.expect((try parseFlags(&.{ "jig", "--model", "fake", "--embed" })).embed);
}

test "the session flags pick a new session, none, the one used last or one by its id" {
    try testing.expectEqual(Flags.Session.new, (try parseFlags(&.{"jig"})).session);
    try testing.expectEqual(Flags.Session.none, (try parseFlags(&.{ "jig", "--no-session" })).session);
    try testing.expectEqual(Flags.Session.last_used, (try parseFlags(&.{ "jig", "--continue" })).session);
    try testing.expectEqualStrings("abc", (try parseFlags(&.{ "jig", "--session", "abc" })).session.id);
    try testing.expectError(error.MissingSession, parseFlags(&.{ "jig", "--session" }));
    try testing.expectEqual(null, (try parseFlags(&.{"jig"})).model);
    try testing.expectEqual(null, (try parseFlags(&.{"jig"})).level);
}

test "-c is a short form of --continue" {
    try testing.expectEqual(Flags.Session.last_used, (try parseFlags(&.{ "jig", "-c" })).session);
}

test "an argument that jig does not know is an error that names it" {
    var unknown: []const u8 = "";
    try testing.expectError(error.UnknownArgument, parseFlagsNaming(&.{ "jig", "--model", "fake", "-x", "--continue" }, &unknown));
    try testing.expectEqualStrings("-x", unknown);
    try testing.expectError(error.UnknownArgument, parseFlagsNaming(&.{ "jig", "--contineu" }, &unknown));
    try testing.expectEqualStrings("--contineu", unknown);
    try testing.expectError(error.UnknownArgument, parseFlagsNaming(&.{ "jig", "prompt" }, &unknown));
    try testing.expectEqualStrings("prompt", unknown);
    // The value of a flag is not an argument of its own.
    try testing.expectEqualStrings("-x", (try parseFlags(&.{ "jig", "--session", "-x" })).session.id);
}

test "the first core gets the flags of the UI, and the next core goes on with the session and leaves its model to it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = [_][]const u8{ "jig", "--model", "fake", "--continue", "--thinking", "high", "--session", "old", "--other" };

    const first = try coreArgs(arena, "/bin/jig", &args, "");
    try testing.expectEqual(args.len + 1, first.len);
    try testing.expectEqualStrings("/bin/jig", first[0]);
    try testing.expectEqualStrings("--embed", first[1]);
    try testing.expectEqualStrings("--model", first[2]);
    try testing.expectEqualStrings("--other", first[first.len - 1]);

    // A core makes the arguments of the core after it from its own.
    const from_core = try coreArgs(arena, "/bin/jig", &.{ "/bin/jig", "--embed", "--restarted", "7", "--session", "old", "--other" }, "new");
    try testing.expectEqual(5, from_core.len);
    try testing.expectEqualStrings("--embed", from_core[1]);
    try testing.expectEqualStrings("--other", from_core[2]);
    try testing.expectEqualStrings("new", from_core[4]);
    try testing.expectEqual(7, (try parseFlags(&.{ "jig", "--restarted", "7" })).restarted.?);
    try testing.expectEqual(null, (try parseFlags(&.{ "jig", "--restarted" })).restarted);

    const next = try coreArgs(arena, "/bin/jig", &args, "new");
    try testing.expectEqual(5, next.len);
    try testing.expectEqualStrings("--other", next[2]);
    try testing.expectEqualStrings("--session", next[3]);
    try testing.expectEqualStrings("new", next[4]);
}

test "fake needs no credentials" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    const config = try configure(&.{ "jig", "--model", "fake" }, map);
    try testing.expectEqualStrings("fake", config.model.name);
    try testing.expect(config.access == .fake);
}

test "a real model needs the account id and a token" {
    var map = try environment(testing.allocator, &.{});
    defer map.deinit();
    try testing.expectError(error.MissingAccountId, configure(&.{ "jig", "--model", "deepseek-v4.1-flash" }, map));

    var with_id = try environment(testing.allocator, &.{.{ "CLOUDFLARE_ACCOUNT_ID", "1" }});
    defer with_id.deinit();
    try testing.expectError(error.MissingApiToken, configure(&.{ "jig", "--model", "deepseek-v4.1-flash" }, with_id));

    var full = try environment(testing.allocator, &.{
        .{ "CLOUDFLARE_ACCOUNT_ID", "1" },
        .{ "CLOUDFLARE_AUTH_TOKEN", "t" },
    });
    defer full.deinit();
    const config = try configure(&.{ "jig", "--model", "deepseek-v4.1-flash" }, full);
    try testing.expectEqualStrings("deepseek-v4.1-flash", config.model.name);
    try testing.expectEqualStrings("@cf/deepseek-ai/deepseek-v4.1-flash-1017", config.model.id);
    const workers_ai = config.access.workers_ai;
    try testing.expectEqualStrings("1", workers_ai.account_id);
    try testing.expectEqualStrings("t", workers_ai.token);
}

test "the API token wins over the auth token" {
    var map = try environment(testing.allocator, &.{
        .{ "CLOUDFLARE_ACCOUNT_ID", "1" },
        .{ "CLOUDFLARE_API_TOKEN", "api" },
        .{ "CLOUDFLARE_AUTH_TOKEN", "auth" },
    });
    defer map.deinit();
    try testing.expectEqualStrings("api", (try configure(&.{"jig"}, map)).access.workers_ai.token);
}

test "the tools prompt shows every tool call as done and then the answer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    var fake: providers.fake.Fake = .{ .io = testing.io, .cwd = dir.root };
    var table: agent.Agent.Providers = .initFill(null);
    table.set(.fake, fake.asProvider());
    const core = try agent.Agent.init(testing.allocator, testing.io, .{
        .environ = testing.environ,
        .providers = table,
        .system_prompt = "system",
        .model = models.indexOf(&models.entries, "fake").?,
        .cwd = dir.root,
    });
    defer core.deinit();
    const ui = try tui.Tui.init(testing.allocator, testing.io);
    defer ui.deinit();
    try core.start();
    defer core.stop();
    try ui.attach(core.sink());
    defer ui.detach();

    try ui.editor.insert("tools");
    try testing.expect(try ui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    {
        var watchdog: Watchdog(tui.Queue) = try .start(&ui.loop.queue);
        defer watchdog.stop();
        while (true) {
            _ = try ui.handle(try ui.loop.queue.pop());
            const items = ui.transcript.items.items;
            const last = if (items.len > 0) items[items.len - 1] else null;
            const answered = last != null and last.? == .assistant and std.mem.eql(u8, last.?.assistant.items, "done");
            if (answered and !ui.view.working) {
                break;
            }
        }
    }
    try testing.expectEqualStrings("ho", try dir.read("fake.txt"));

    var screen: Fixture = undefined;
    try screen.init(40, 240);
    defer screen.deinit();
    try ui.draw(screen.win);

    const user_bg = 8;
    const ok_bg = 2;
    const expected = [_]struct { prefix: []const u8, bg: ?u8 }{
        .{ .prefix = " tools ", .bg = user_bg },
        .{ .prefix = "running the tools ", .bg = null },
        .{ .prefix = " write ", .bg = ok_bg },
        .{ .prefix = " read ", .bg = ok_bg },
        .{ .prefix = " 1 file(s), 1 lines ", .bg = ok_bg },
        .{ .prefix = " edit ", .bg = ok_bg },
        .{ .prefix = " bash cat fake.txt ", .bg = ok_bg },
        .{ .prefix = " exit 0, ", .bg = ok_bg },
        .{ .prefix = "done ", .bg = null },
    };
    var found: usize = 0;
    var line: u16 = 0;
    while (line < screen.win.height and found < expected.len) : (line += 1) {
        const want = expected[found];
        if (!std.mem.startsWith(u8, try screen.row(line, arena), want.prefix)) {
            continue;
        }
        if (want.bg) |bg| {
            try testing.expectEqual(vaxis.Color{ .index = bg }, screen.style(0, line).bg);
        }
        found += 1;
    }
    try testing.expectEqual(expected.len, found);
}

/// The rows that a TUI shows above its prompt after `prompt` ran, or after
/// the replay of a session when `prompt` is null.
fn shownRows(arena: std.mem.Allocator, core: *agent.Agent, prompt: ?[]const u8) ![]const []const u8 {
    const ui = try tui.Tui.init(testing.allocator, testing.io);
    defer ui.deinit();
    try ui.attach(core.sink());
    defer ui.detach();
    if (prompt) |text| {
        try ui.editor.insert(text);
        try testing.expect(try ui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    }
    {
        var watchdog: Watchdog(tui.Queue) = try .start(&ui.loop.queue);
        defer watchdog.stop();
        while (true) {
            const event = try ui.loop.queue.pop();
            const last = event == .core and if (prompt == null) event.core == .replay_end else event.core == .agent_end;
            _ = try ui.handle(event);
            if (last) {
                break;
            }
        }
    }
    var screen: Fixture = undefined;
    try screen.init(40, 120);
    defer screen.deinit();
    try ui.draw(screen.win);
    // The last rows hold the prompt and the footer.
    const rows = try arena.alloc([]const u8, screen.win.height - 4);
    for (rows, 0..) |*row, line| row.* = try screen.row(@intCast(line), arena);
    return rows;
}

test "a TUI that attaches to a core with an earlier session shows the same rows as the TUI that ran it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var state = testing.tmpDir(.{});
    defer state.cleanup();
    const id = "20260102T030405-0123abcd";

    var fake: providers.fake.Fake = .{ .io = testing.io, .cwd = dir.root };
    var table: agent.Agent.Providers = .initFill(null);
    table.set(.fake, fake.asProvider());
    var options: agent.Agent.Options = .{
        .environ = testing.environ,
        .providers = table,
        .system_prompt = "system",
        .model = models.indexOf(&models.entries, "fake").?,
        .cwd = dir.root,
    };

    var journal: sessions.Journal = undefined;
    try journal.create(testing.io, state.dir, id, dir.root);
    options.journal = &journal;
    const before = before: {
        defer journal.close();
        const core = try agent.Agent.init(testing.allocator, testing.io, options);
        defer core.deinit();
        try core.start();
        break :before try shownRows(arena, core, "tools");
    };

    const loaded = try journal.open(testing.allocator, testing.io, state.dir, id, &models.entries);
    defer journal.close();
    testing.allocator.free(loaded.id);
    testing.allocator.free(loaded.selection.?.model);
    options.history = loaded.history;
    const core = try agent.Agent.init(testing.allocator, testing.io, options);
    defer core.deinit();
    try core.start();
    const after = try shownRows(arena, core, null);

    var filled: usize = 0;
    for (before, after) |want, got| {
        try testing.expectEqualStrings(want, got);
        filled += @intFromBool(std.mem.trim(u8, want, " ").len > 0);
    }
    try testing.expect(filled >= 9);
}
