//! Shims: copies of the `jig` binary for each command in `jig.sandbox.commands`,
//! placed first on PATH. The sandbox allows shims to run outside itself. Each
//! shim queries the core over its private socket and either execs the real
//! command under its own sandbox profile or exits with a denial reason. UIs
//! connect to the same socket.

const std = @import("std");
const builtin = @import("builtin");

const protocol = @import("../protocol/protocol.zig");
const sandbox = @import("sandbox.zig");
const denials = @import("denials.zig");
const wire = @import("../protocol/wire.zig");
const Latch = @import("../base/Latch.zig");
const runtime = @import("../runtime/runtime.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;

/// Evaluates function-valued entries in `jig.sandbox.commands`.
pub const Judge = struct {
    ctx: *anyopaque,
    /// Runs the Lua decision callback `function` for `check` of the agent
    /// `agent`, or of none when it is empty (allocating in `arena`).
    /// Returns null if abandoned or canceled while waiting.
    decide: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        function: u32,
        check: runtime.Check,
        agent: []const u8,
        abandoned: *const runtime.Abandoned,
    ) Allocator.Error!?sandbox.Decision,
};

/// The shims of one core and the policy that answers them.
pub const Shims = struct {
    gpa: Allocator,
    /// The directory of the shims.
    bin: []const u8,
    decider: runtime.Decider,

    /// Copies the pinned program for each shim in `bin`. The caller owns
    /// the runtime directory.
    pub fn create(
        gpa: Allocator,
        io: Io,
        staged: runtime.Runtime,
        bin: []const u8,
        names: []const []const u8,
        decider: runtime.Decider,
    ) !*Shims {
        try Io.Dir.cwd().createDir(io, bin, .fromMode(0o700));
        errdefer runtime.removeRoot(io, bin);
        for (names) |name| {
            const shim = try Io.Dir.path.join(gpa, &.{ bin, name });
            defer gpa.free(shim);
            try runtime.clone(gpa, io, staged.launcher.?, shim);
        }
        const self = try gpa.create(Shims);
        self.* = .{ .gpa = gpa, .bin = bin, .decider = decider };
        return self;
    }

    pub fn destroy(self: *Shims) void {
        self.gpa.destroy(self);
    }
};

/// Immutable pair of command policies and their matching Lua judge.
/// Both come from the same configuration generation so function refs always
/// resolve against the Lua VM that created them.
pub const Rules = struct {
    commands: []const sandbox.Command = &.{},
    judge: ?Judge = null,
};

/// Evaluates per-command sandbox policies against base rules.
pub const Policies = struct {
    io: Io,
    base: []const sandbox.Spec,
    /// Atomically swapped on in-place reload. Points into the active
    /// generation's arena until retired generations are reclaimed.
    rules: std.atomic.Value(*const Rules),
    places: sandbox.Places,
    /// Shim runtime root directory, hidden from all sandboxed commands.
    root: []const u8,
    bin: []const u8,
    env: *const std.process.Environ.Map,
    base_policy: *sandbox.Policy,
    in_flight: std.atomic.Value(u32) = .init(0),
    asker: ?runtime.Asker = null,
    /// Ends a command's prompt when its bash call ends. Null leaves the
    /// prompt open until the command ends.
    calls: ?*sandbox.Calls = null,

    fn placesOf(self: *Policies, request: runtime.Check) sandbox.Places {
        if (self.placesOfCall(request.call)) |places| return places;
        var places = self.places;
        if (request.cwd.len > 0) places.cwd = request.cwd;
        return places;
    }

    fn placesOfCall(self: *Policies, call: u64) ?sandbox.Places {
        const calls = self.calls orelse return null;
        const limits = calls.limitsOf(self.io, call) orelse return null;
        return limits.places;
    }

    /// Publishes `next` for all subsequent policy evaluations without locking.
    pub fn swapRules(self: *Policies, next: *const Rules) void {
        self.rules.store(next, .release);
    }

    /// Number of policy checks currently reading `rules`.
    pub fn inFlight(self: *const Policies) u32 {
        return self.in_flight.load(.acquire);
    }

    pub fn decider(self: *Policies) runtime.Decider {
        return .{ .ctx = self, .decide = decide };
    }

    fn decide(
        ctx: *anyopaque,
        arena: Allocator,
        request: runtime.Check,
        abandoned: *const runtime.Abandoned,
    ) Allocator.Error!runtime.Checked {
        const self: *Policies = @ptrCast(@alignCast(ctx));
        return self.answer(arena, request, abandoned);
    }

    /// Resolves the verdict and profile for `request` in `arena`. May wait on
    /// config callbacks or user confirmation until `abandoned` is set.
    pub fn answer(
        self: *Policies,
        arena: Allocator,
        request: runtime.Check,
        abandoned: *const runtime.Abandoned,
    ) Allocator.Error!runtime.Checked {
        _ = self.in_flight.fetchAdd(1, .acq_rel);
        defer _ = self.in_flight.fetchSub(1, .acq_rel);
        const active = self.rules.load(.acquire);
        const command = for (active.commands) |entry| {
            if (std.mem.eql(u8, entry.name, request.command)) break entry;
        } else return denied(arena, "the sandbox has no entry for {s}", .{request.command});
        const agent = if (self.calls) |calls| try calls.agentOf(arena, self.io, request.call) else "";
        const decision = switch (command.decision) {
            .function => |function| decision: {
                const judge = active.judge orelse return denied(arena, "nothing can decide for {s}", .{command.name});
                break :decision try judge.decide(judge.ctx, arena, function, request, agent, abandoned) orelse
                    return denied(arena, "{s} ended before jig decided", .{command.name});
            },
            else => command.decision,
        };
        switch (decision) {
            .deny => |reason| return .{ .verdict = .deny, .reason = reason },
            .function => return denied(arena, "the function for {s} answered with a function", .{command.name}),
            .rules => |rules| return self.allowed(arena, command.name, rules, request),
            .ask => |rules| {
                const checked = try self.allowed(arena, command.name, rules, request);
                if (checked.verdict == .deny) return checked;
                const line = try commandLine(arena, request);
                const asker = self.asker orelse return denied(arena, "no one can allow {s}", .{line});

                const here = std.mem.eql(
                    u8,
                    std.mem.trimEnd(u8, request.cwd, "/"),
                    std.mem.trimEnd(u8, (self.placesOfCall(request.call) orelse self.places).cwd, "/"),
                );
                const question = if (here)
                    try arena.print("Run {s}?", .{line})
                else
                    try arena.print("Run {s} in {s}?", .{ line, request.cwd });
                var call_ended: Latch = .{};
                var wait: sandbox.Calls.Wait = .{ .call = request.call, .ended = &call_ended };
                if (self.calls) |calls| if (request.call != 0) calls.follow(self.io, &wait);
                defer if (self.calls) |calls| calls.unfollow(self.io, &wait);
                const yes = !abandoned.isSet() and !call_ended.isSet() and
                    asker.ask(asker.ctx, agent, question, &.{ abandoned, &call_ended });
                // A yes after the command or its call ended allows nothing.
                if (abandoned.isSet()) return denied(arena, "{s} ended before the user allowed it", .{command.name});
                if (call_ended.isSet()) {
                    return denied(arena, "the bash call ended before the user allowed {s}", .{command.name});
                }
                if (!yes) return denied(arena, "the user did not allow {s}", .{line});
                return checked;
            },
        }
    }

    fn allowed(
        self: *Policies,
        arena: Allocator,
        name: []const u8,
        rules: sandbox.Spec,
        request: runtime.Check,
    ) Allocator.Error!runtime.Checked {
        const call = request.call;
        const path = try find(arena, self.io, self.env.get("PATH") orelse "", name, self.bin) orelse
            return denied(arena, "{s}: command not found", .{name});
        var problems: std.ArrayList([]const u8) = .empty;
        var policy = try sandbox.buildFor(arena, self.io, self.base, rules, self.placesOf(request), &problems);
        policy.hidden_sockets = &.{self.root};
        var env: std.ArrayList([]const u8) = .empty;
        for (self.env.keys(), self.env.values()) |variable, value| {
            if (!policy.passes(variable) or self.base_policy.passes(variable)) continue;
            try env.append(arena, try arena.print("{s}={s}", .{ variable, value }));
        }
        var tag_buffer: [denials.max_tag]u8 = undefined;
        const profile = try sandbox.tagged(
            arena,
            try policy.profile(arena),
            denials.tag(&tag_buffer, std.c.getpid(), call),
        );
        return .{ .verdict = .allow, .path = path, .profile = profile, .env = env.items };
    }

    /// Lists commands whose per-command rules allow an access the base denies.
    pub fn hints(self: *Policies) sandbox.Hints {
        return .{ .ctx = self, .may = may };
    }

    fn may(
        ctx: *anyopaque,
        arena: Allocator,
        places: ?sandbox.Places,
        access: sandbox.Access,
        path: []const u8,
    ) Allocator.Error![]const []const u8 {
        const self: *Policies = @ptrCast(@alignCast(ctx));
        _ = self.in_flight.fetchAdd(1, .acq_rel);
        defer _ = self.in_flight.fetchSub(1, .acq_rel);
        const active = self.rules.load(.acquire);
        const here = places orelse self.places;
        var names: std.ArrayList([]const u8) = .empty;
        for (active.commands) |command| {
            // A function decides only at a run, so it has no rules to look at.
            const rules = switch (command.decision) {
                .rules, .ask => |rules| rules,
                .deny, .function => continue,
            };
            var problems: std.ArrayList([]const u8) = .empty;
            const policy = try sandbox.buildFor(arena, self.io, self.base, rules, here, &problems);
            if (policy.allows(access, path)) try names.append(arena, command.name);
        }
        return names.items;
    }
};

fn denied(
    arena: Allocator,
    comptime format: []const u8, // ziglint-ignore: Z023
    args: anytype,
) Allocator.Error!runtime.Checked {
    return .{ .verdict = .deny, .reason = try arena.print(format, args) };
}

fn commandLine(arena: Allocator, request: runtime.Check) Allocator.Error![]const u8 {
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, request.command);
    for (request.args) |arg| {
        try line.append(arena, ' ');
        const plain = arg.len > 0 and for (arg) |char| {
            if (!std.ascii.isAlphanumeric(char) and std.mem.findScalar(u8, "-_./=:,+@%", char) == null) break false;
        } else true;
        if (plain) {
            try line.appendSlice(arena, arg);
            continue;
        }
        try line.append(arena, '\'');
        for (arg) |char| {
            if (char == '\'') try line.appendSlice(arena, "'\\''") else try line.append(arena, char);
        }
        try line.append(arena, '\'');
    }
    return line.items;
}

/// Finds the first executable `name` in `PATH` (`path`), skipping `skip`.
pub fn find(
    arena: Allocator,
    io: Io,
    path: []const u8,
    name: []const u8,
    skip: ?[]const u8,
) Allocator.Error!?[]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        if (skip) |other| if (std.mem.eql(u8, dir, other)) continue;
        const candidate = try Io.Dir.path.join(arena, &.{ dir, name });
        if (!isExecutableFile(io, candidate)) continue;
        return candidate;
    }
    return null;
}

/// Finds all executable files named `name` in `PATH` (`path`).
pub fn findAll(
    arena: Allocator,
    io: Io,
    path: []const u8,
    name: []const u8,
) Allocator.Error![]const []const u8 {
    var matches: std.ArrayList([]const u8) = .empty;
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        const candidate = try Io.Dir.path.join(arena, &.{ dir, name });
        if (!isExecutableFile(io, candidate)) continue;
        try matches.append(arena, candidate);
    }
    return matches.items;
}

fn isExecutableFile(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind != .directory;
}

extern "c" fn proc_pidpath(pid: c_int, buffer: [*]u8, size: u32) c_int;
extern "c" fn sandbox_check(pid: c_int, operation: ?[*:0]const u8, filter: c_int, ...) c_int;

/// Kernel-reported path of the current executable (cannot be spoofed via `argv[0]`).
/// Returns null on unsupported platforms.
pub fn imagePath(buffer: []u8) ?[]const u8 {
    if (!builtin.os.tag.isDarwin()) return null;
    const len = proc_pidpath(std.c.getpid(), buffer.ptr, @intCast(buffer.len));
    if (len <= 0) return null;
    return buffer[0..@intCast(len)];
}

/// Returns whether `image` sits in a core shim `bin` directory beside its socket.
pub fn isShim(io: Io, image: []const u8) bool {
    const bin = Io.Dir.path.dirname(image) orelse return false;
    if (!std.mem.eql(u8, Io.Dir.path.basename(bin), "bin")) return false;
    const root = Io.Dir.path.dirname(bin) orelse return false;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const socket = std.mem.print(&buffer, "{s}/{s}", .{ root, runtime.socket_name }) catch return false;
    Io.Dir.cwd().access(io, socket, .{}) catch return false;
    return true;
}

/// Shim entry point for `image` with `args` (from `argv[1]`). Queries the core
/// socket and execs the allowed command in place, or returns a non-zero exit
/// code on denial or error.
pub fn run(
    arena: Allocator,
    io: Io,
    image: []const u8,
    args: []const []const u8,
    env: *std.process.Environ.Map,
    err: *Io.Writer,
) u8 {
    return runOrFail(arena, io, image, args, env, err) catch |failure| {
        // ziglint-ignore: Z026
        err.print("jig: cannot run {s}: {t}\n", .{ Io.Dir.path.basename(image), failure }) catch {};
        // ziglint-ignore: Z026
        err.flush() catch {};
        return 126;
    };
}

fn runOrFail(
    arena: Allocator,
    io: Io,
    image: []const u8,
    args: []const []const u8,
    env: *std.process.Environ.Map,
    err: *Io.Writer,
) !u8 {
    const name = Io.Dir.path.basename(image);
    const bin = Io.Dir.path.dirname(image).?;
    // Already inside a per-command sandbox; exec the real binary directly.
    if (comptime builtin.os.tag.isDarwin()) {
        if (sandbox_check(std.c.getpid(), null, 0) == 1) {
            const path = try find(arena, io, env.get("PATH") orelse "", name, bin) orelse return error.CommandNotFound;
            return exec(arena, io, path, args, env);
        }
    }

    const socket = try Io.Dir.path.join(arena, &.{ Io.Dir.path.dirname(bin).?, runtime.socket_name });
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buffer[0..try std.process.currentPath(io, &cwd_buffer)];
    const call = std.fmt.parseInt(u64, env.get(sandbox.call_variable) orelse "0", 10) catch 0;
    const outcome = query(
        arena,
        io,
        socket,
        .{ .command = name, .args = args, .cwd = cwd, .call = call },
    ) catch |failure| {
        if (failure != error.NoAnswer) return failure;
        try err.print("jig: cannot run {s}: the core did not answer\n", .{name});
        try err.flush();
        return 126;
    };
    const checked = switch (outcome) {
        .result => |result| result.sandbox_run,
        .err => |failure| {
            try err.print(
                "jig: cannot run {s}: {t}{s}{s}\n",
                .{ name, failure.code, if (failure.message.len == 0) "" else ": ", failure.message },
            );
            try err.flush();
            return 126;
        },
    };
    switch (checked.verdict) {
        .deny => {
            try err.print("jig: {s}\n", .{checked.reason});
            try err.flush();
            return 1;
        },
        .allow => {
            try putAll(env, checked.env);
            var detail: []const u8 = "";
            const profile = try arena.dupeSentinel(u8, checked.profile, 0);
            sandbox.enter(profile, &detail) catch |failure| {
                try err.print(
                    "jig: cannot apply the sandbox of {s}: {s}{s}{t}\n",
                    .{ name, detail, if (detail.len == 0) "" else ": ", failure },
                );
                try err.flush();
                return 126;
            };
            return exec(arena, io, checked.path, args, env);
        },
    }
}

fn query(arena: Allocator, io: Io, socket: []const u8, check: runtime.Check) !protocol.Response.Outcome {
    const stream = try (try runtime.unixAddress(socket)).connect(io);
    defer stream.close(io);
    var out_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    wire.writeRequest(
        &writer.interface,
        .{ .id = 1, .method = .{ .sandbox_run = check } },
    ) catch return error.NoAnswer;
    writer.interface.flush() catch return error.NoAnswer;

    var in_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var answer: Io.Writer.Allocating = .init(arena);
    _ = reader.interface.streamDelimiterLimit(
        &answer.writer,
        '\n',
        .limited(runtime.max_line),
    ) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => error.NoAnswer,
    };
    _ = reader.interface.takeByte() catch return error.NoAnswer;
    const line = answer.written();
    return switch (try wire.readMessage(arena, line, .{ .of = runtime.checkOf })) {
        .response => |response| response.outcome,
        else => error.NoAnswer,
    };
}

fn putAll(env: *std.process.Environ.Map, pairs: []const []const u8) !void {
    for (pairs) |pair| {
        const equals = std.mem.findScalar(u8, pair, '=') orelse continue;
        try env.put(pair[0..equals], pair[equals + 1 ..]);
    }
}

fn exec(arena: Allocator, io: Io, path: []const u8, args: []const []const u8, env: *const std.process.Environ.Map) !u8 {
    const argv = try arena.alloc([]const u8, args.len + 1);
    argv[0] = path;
    @memcpy(argv[1..], args);
    return std.process.replace(
        io,
        .{ .exe = .{ .explicit = .{ .dir = Io.Dir.cwd(), .path = path } }, .argv = argv, .environ_map = env },
    );
}

const testing = std.testing;
const helpers = @import("../testing.zig");

test "find takes the first program in PATH outside the directory to skip" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "shims", "a", "b" }) |dir| {
        try tmp.dir.createDirPath(testing.io, dir);
        try tmp.dir.writeFile(
            testing.io,
            .{
                .sub_path = try Io.Dir.path.join(arena, &.{ dir, "tool" }),
                .data = "",
                .flags = .{ .permissions = .executable_file },
            },
        );
    }
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const shims = try Io.Dir.path.join(arena, &.{ root, "shims" });
    const path = try arena.print("{s}:{s}/a:{s}/b", .{ shims, root, root });
    try testing.expectEqualStrings(
        try Io.Dir.path.join(arena, &.{ root, "a/tool" }),
        (try find(arena, testing.io, path, "tool", shims)).?,
    );
    try testing.expectEqualStrings(
        try Io.Dir.path.join(arena, &.{ shims, "tool" }),
        (try find(arena, testing.io, path, "tool", null)).?,
    );
    try testing.expectEqual(null, try find(arena, testing.io, path, "missing", shims));
    try tmp.dir.createDirPath(testing.io, "c/tool");
    const with_dir = try arena.print("{s}/a:{s}/b:{s}/c", .{ root, root, root });
    const all = try findAll(arena, testing.io, with_dir, "tool");
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqualStrings(try Io.Dir.path.join(arena, &.{ root, "a/tool" }), all[0]);
    try testing.expectEqualStrings(try Io.Dir.path.join(arena, &.{ root, "b/tool" }), all[1]);
}

test "shim ask entries run only on approval and respect abandonment" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "tool", .data = "", .flags = .{ .permissions = .executable_file } },
    );
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", dir);

    const Fakes = struct {
        io: Io,
        yes: bool = true,
        questions: std.ArrayList([]const u8) = .empty,
        abandon: ?*runtime.Abandoned = null,

        const Self = @This();

        fn ask(ctx: *anyopaque, _: []const u8, question: []const u8, _: []const *const Latch) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.abandon) |flag| flag.set(self.io);
            self.questions.append(
                testing.allocator,
                testing.allocator.dupe(u8, question) catch unreachable,
            ) catch unreachable;
            return self.yes;
        }
    };
    var fakes: Fakes = .{ .io = testing.io };
    defer {
        for (fakes.questions.items) |question| testing.allocator.free(question);
        fakes.questions.deinit(testing.allocator);
    }

    const base: []const sandbox.Spec = &.{.{}};
    const places: sandbox.Places = .{ .cwd = "/work" };
    var problems: std.ArrayList([]const u8) = .empty;
    var base_policy = try sandbox.build(arena, testing.io, base, places, &problems);
    const rules: Rules = .{ .commands = &.{.{ .name = "tool", .decision = .{ .ask = .{} } }} };
    var policies: Policies = .{
        .io = testing.io,
        .base = base,
        .rules = .init(&rules),
        .places = places,
        .root = "/nowhere",
        .bin = "/nowhere/bin",
        .env = &env,
        .base_policy = &base_policy,
    };

    var live: runtime.Abandoned = .{};
    const running = &live;
    const push: runtime.Check = .{ .command = "tool", .args = &.{ "push", "a b", "it's" }, .cwd = "/work" };
    try testing.expectEqualStrings(
        "no one can allow tool push 'a b' 'it'\\''s'",
        (try policies.answer(arena, push, running)).reason,
    );

    policies.asker = .{ .ctx = &fakes, .ask = Fakes.ask };
    const allowed = try policies.answer(arena, push, running);
    try testing.expectEqual(.allow, allowed.verdict);
    try testing.expect(std.mem.endsWith(u8, allowed.path, "/tool"));
    try testing.expectEqualStrings("Run tool push 'a b' 'it'\\''s'?", fakes.questions.items[0]);

    fakes.yes = false;
    const refused = try policies.answer(arena, .{ .command = "tool", .cwd = "/elsewhere" }, running);
    try testing.expectEqual(.deny, refused.verdict);
    try testing.expectEqualStrings("the user did not allow tool", refused.reason);
    try testing.expectEqualStrings("Run tool in /elsewhere?", fakes.questions.items[1]);

    // A run that no one waits for asks no one.
    fakes.yes = true;
    var gone: runtime.Abandoned = .{};
    gone.set(testing.io);
    try testing.expectEqualStrings(
        "tool ended before the user allowed it",
        (try policies.answer(arena, .{ .command = "tool" }, &gone)).reason,
    );
    try testing.expectEqual(@as(usize, 2), fakes.questions.items.len);
    var ending: runtime.Abandoned = .{};
    fakes.abandon = &ending;
    try testing.expectEqualStrings(
        "tool ended before the user allowed it",
        (try policies.answer(arena, .{ .command = "tool" }, &ending)).reason,
    );
    try testing.expectEqual(@as(usize, 3), fakes.questions.items.len);
}

test "an ask prompt ends with its bash call while other entries outlive the call" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "tool", "free" }) |name| try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = name, .data = "", .flags = .{ .permissions = .executable_file } },
    );
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", dir);

    var calls: sandbox.Calls = .{};
    const Fakes = struct {
        io: Io,
        calls: *sandbox.Calls,
        asked: usize = 0,
        /// The agent of the last question.
        agent: []const u8 = "",
        /// The call that ends while the user decides.
        ends: ?u64 = null,

        const Self = @This();

        fn ask(ctx: *anyopaque, agent: []const u8, _: []const u8, ends: []const *const Latch) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.asked += 1;
            self.agent = agent;
            if (self.ends) |call| self.calls.end(self.io, call);
            for (ends) |latch| if (latch.isSet()) return false;
            return true;
        }
    };
    var fakes: Fakes = .{ .io = testing.io, .calls = &calls };
    const base: []const sandbox.Spec = &.{.{}};
    const places: sandbox.Places = .{ .cwd = "/work" };
    var problems: std.ArrayList([]const u8) = .empty;
    var base_policy = try sandbox.build(arena, testing.io, base, places, &problems);
    const rules: Rules = .{
        .commands = &.{
            .{ .name = "tool", .decision = .{ .ask = .{} } },
            .{ .name = "free", .decision = .{ .rules = .{} } },
        },
    };
    var policies: Policies = .{
        .io = testing.io,
        .base = base,
        .rules = .init(&rules),
        .places = places,
        .root = "/nowhere",
        .bin = "/nowhere/bin",
        .env = &env,
        .base_policy = &base_policy,
        .asker = .{ .ctx = &fakes, .ask = Fakes.ask },
        .calls = &calls,
    };
    var live: runtime.Abandoned = .{};

    const call = try calls.start(testing.io, null, "s/2");
    try testing.expectEqual(.allow, (try policies.answer(arena, .{ .command = "tool", .call = call }, &live)).verdict);
    try testing.expectEqualStrings("s/2", fakes.agent);
    fakes.ends = call;
    try testing.expectEqualStrings(
        "the bash call ended before the user allowed tool",
        (try policies.answer(arena, .{ .command = "tool", .call = call }, &live)).reason,
    );
    try testing.expectEqual(2, fakes.asked);
    try testing.expectEqualStrings(
        "the bash call ended before the user allowed tool",
        (try policies.answer(arena, .{ .command = "tool", .call = call }, &live)).reason,
    );
    try testing.expectEqual(2, fakes.asked);
    try testing.expectEqual(.allow, (try policies.answer(arena, .{ .command = "free", .call = call }, &live)).verdict);
}

test "a check takes the rules of its call's place, or of the directory it runs in without one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "tool", .data = "", .flags = .{ .permissions = .executable_file } },
    );
    for ([_][]const u8{ "work", "other", "elsewhere" }) |name| try tmp.dir.createDirPath(testing.io, name);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const work = try Io.Dir.path.join(arena, &.{ dir, "work" });
    const other = try Io.Dir.path.join(arena, &.{ dir, "other" });
    const elsewhere = try Io.Dir.path.join(arena, &.{ dir, "elsewhere" });
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", dir);

    const base: []const sandbox.Spec = &.{.{}};
    var problems: std.ArrayList([]const u8) = .empty;
    const places: sandbox.Places = .{ .cwd = work };
    var base_policy = try sandbox.build(arena, testing.io, base, places, &problems);
    const other_places: sandbox.Places = .{ .cwd = other };
    const other_limits: sandbox.Sandbox = .{
        .cwd = other,
        .policy = try sandbox.build(arena, testing.io, base, other_places, &problems),
        .places = other_places,
    };
    var calls: sandbox.Calls = .{};
    const rules: Rules = .{
        .commands = &.{.{ .name = "tool", .decision = .{ .rules = .{ .write = .{ .allow = &.{"."} } } } }},
    };
    var policies: Policies = .{
        .io = testing.io,
        .base = base,
        .rules = .init(&rules),
        .places = places,
        .root = "/nowhere",
        .bin = "/nowhere/bin",
        .env = &env,
        .base_policy = &base_policy,
        .calls = &calls,
    };
    var live: runtime.Abandoned = .{};

    const call = try calls.start(testing.io, &other_limits, "s");
    const in_other = try policies.answer(arena, .{ .command = "tool", .call = call, .cwd = elsewhere }, &live);
    try testing.expect(std.mem.find(u8, in_other.profile, other) != null);
    try testing.expect(std.mem.find(u8, in_other.profile, elsewhere) == null);
    calls.end(testing.io, call);

    const unknown = try policies.answer(arena, .{ .command = "tool", .call = call, .cwd = elsewhere }, &live);
    try testing.expect(std.mem.find(u8, unknown.profile, elsewhere) != null);
    try testing.expect(std.mem.find(u8, unknown.profile, work) == null);
}

test "shim function entries decide each run dynamically" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "gate", .data = "", .flags = .{ .permissions = .executable_file } },
    );
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", dir);

    const Fakes = struct {
        fn ask(_: *anyopaque, _: []const u8, _: []const u8, _: []const *const Latch) bool {
            return false;
        }

        fn decide(
            _: *anyopaque,
            _: Allocator,
            function: u32,
            check: runtime.Check,
            _: []const u8,
            _: *const runtime.Abandoned,
        ) Allocator.Error!?sandbox.Decision {
            std.debug.assert(function == 7);
            if (check.args.len > 0 and std.mem.eql(u8, check.args[0], "push")) return .{ .ask = .{} };
            return .{ .deny = "only push" };
        }
    };
    var fakes: Fakes = .{};

    const base: []const sandbox.Spec = &.{.{}};
    const places: sandbox.Places = .{ .cwd = "/work" };
    var problems: std.ArrayList([]const u8) = .empty;
    var base_policy = try sandbox.build(arena, testing.io, base, places, &problems);
    const no_judge: Rules = .{ .commands = &.{.{ .name = "gate", .decision = .{ .function = 7 } }} };
    const with_judge: Rules = .{
        .commands = &.{.{ .name = "gate", .decision = .{ .function = 7 } }},
        .judge = .{ .ctx = &fakes, .decide = Fakes.decide },
    };
    var policies: Policies = .{
        .io = testing.io,
        .base = base,
        .rules = .init(&no_judge),
        .places = places,
        .root = "/nowhere",
        .bin = "/nowhere/bin",
        .env = &env,
        .base_policy = &base_policy,
        .asker = .{ .ctx = &fakes, .ask = Fakes.ask },
    };

    var live: runtime.Abandoned = .{};
    try testing.expectEqualStrings(
        "nothing can decide for gate",
        (try policies.answer(arena, .{ .command = "gate" }, &live)).reason,
    );
    policies.swapRules(&with_judge);
    try testing.expectEqualStrings(
        "only push",
        (try policies.answer(arena, .{ .command = "gate", .args = &.{"pull"} }, &live)).reason,
    );
    try testing.expectEqualStrings(
        "the user did not allow gate push",
        (try policies.answer(arena, .{ .command = "gate", .args = &.{"push"}, .cwd = "/work" }, &live)).reason,
    );
    try testing.expectEqual(@as(u32, 0), policies.inFlight());
}

test "a shim reports a missing answer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = try helpers.TempDir.init(testing.io);
    defer tmp.cleanup();
    const socket = try Io.Dir.path.join(arena, &.{ tmp.path(), runtime.socket_name });
    var server = try (try runtime.unixAddress(socket)).listen(io, .{});
    defer server.deinit(io);

    const Answer = struct {
        fn once(server_io: Io, listening: *net.Server, line: []const u8) !void {
            const stream = try listening.accept(server_io);
            defer stream.close(server_io);
            var in_buffer: [4096]u8 = undefined;
            var reader = stream.reader(server_io, &in_buffer);
            _ = try reader.interface.discardDelimiterInclusive('\n');
            var out_buffer: [4096]u8 = undefined;
            var writer = stream.writer(server_io, &out_buffer);
            try writer.interface.writeAll(line);
            try writer.interface.flush();
        }
    };
    var answering = try io.concurrent(Answer.once, .{ io, &server, "" });
    const asked = query(arena, io, socket, .{ .command = "tool" });
    // ziglint-ignore: Z026
    answering.cancel(io) catch {};
    try testing.expectError(error.NoAnswer, asked);
}
