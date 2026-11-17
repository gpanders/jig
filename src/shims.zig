//! Shims: copies of the jig program, one for each command with an entry in
//! `jig.sandbox.commands`, in a directory first on the PATH of commands. The
//! sandbox lets them start outside itself. A shim asks the core over a socket
//! that only shims can reach, and runs what the core answers: the command in
//! its own sandbox, or nothing with a reason.

const std = @import("std");
const builtin = @import("builtin");

const protocol = @import("protocol.zig");
const sandbox = @import("sandbox.zig");
const denials = @import("denials.zig");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = std.Io.net;

/// The name of the socket in the directory of a core's shims.
const socket_name = "core.sock";

pub const Check = protocol.ui.SandboxCheck;
pub const Checked = protocol.core.Checked;

pub const Error = Allocator.Error || error{Busy};

/// Decides what a command gets. Called from any task, once for each run.
/// The answer is in `arena`.
pub const Decider = struct {
    ctx: *anyopaque,
    decide: *const fn (ctx: *anyopaque, arena: Allocator, check: Check) Error!Checked,
};

/// Runs the entries of `jig.sandbox.commands` that are functions.
pub const Judge = struct {
    ctx: *anyopaque,
    /// What the function `function` decides for `check`, in `arena`, and
    /// never another function. With `wait` false, null when the config is
    /// busy.
    decide: *const fn (ctx: *anyopaque, arena: Allocator, function: u32, check: Check, wait: bool) Allocator.Error!?sandbox.Decision,
};

/// Asks the user whether a command may run, and waits for the answer.
pub const Asker = struct {
    ctx: *anyopaque,
    /// True when the user allows it. A question that no one answers is a no.
    ask: *const fn (ctx: *anyopaque, question: []const u8) bool,
};

/// The shims of one core, and the socket that answers them.
pub const Shims = struct {
    gpa: Allocator,
    io: Io,
    /// `$TMPDIR/jig-<uid>/<pid>`, a real path.
    root: []const u8,
    /// The directory of the shims, in `root`.
    bin: []const u8,
    server: net.Server,
    decider: Decider,
    accepting: ?Io.Future(void) = null,
    answering: Io.Group = .init,

    /// Makes the shims for `names` as copies of `program` in the directory
    /// `at` (see `rootPath`), and answers them with `decider` until
    /// `destroy`. Removes the directories that cores which ended left behind.
    pub fn create(gpa: Allocator, io: Io, at: []const u8, program: []const u8, names: []const []const u8, decider: Decider) !*Shims {
        const parent = std.fs.path.dirname(at).?;
        _ = try Io.Dir.cwd().createDirPathStatus(io, parent, .fromMode(0o700));
        removeStale(io, gpa, parent);

        const root = try gpa.dupe(u8, at);
        errdefer gpa.free(root);
        Io.Dir.cwd().deleteTree(io, root) catch {};
        try Io.Dir.cwd().createDir(io, root, .fromMode(0o700));
        errdefer Io.Dir.cwd().deleteTree(io, root) catch {};
        const bin = try std.fs.path.join(gpa, &.{ root, "bin" });
        errdefer gpa.free(bin);
        try Io.Dir.cwd().createDir(io, bin, .fromMode(0o700));
        for (names) |name| {
            const shim = try std.fs.path.join(gpa, &.{ bin, name });
            defer gpa.free(shim);
            try clone(io, gpa, program, shim);
        }

        const socket = try std.fs.path.join(gpa, &.{ root, socket_name });
        defer gpa.free(socket);
        const address = try net.UnixAddress.init(socket);
        var server = try address.listen(io, .{});
        errdefer server.deinit(io);

        const self = try gpa.create(Shims);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .root = root, .bin = bin, .server = server, .decider = decider };
        self.accepting = try io.concurrent(accept, .{self});
        return self;
    }

    pub fn destroy(self: *Shims) void {
        const io = self.io;
        if (self.accepting) |*task| task.cancel(io);
        self.answering.cancel(io);
        self.server.deinit(io);
        Io.Dir.cwd().deleteTree(io, self.root) catch {};
        self.gpa.free(self.bin);
        self.gpa.free(self.root);
        self.gpa.destroy(self);
    }

    fn accept(self: *Shims) void {
        while (true) {
            const stream = self.server.accept(self.io) catch |err| switch (err) {
                error.Canceled => return,
                else => continue,
            };
            self.answering.concurrent(self.io, answer, .{ self, stream }) catch {
                stream.close(self.io);
            };
        }
    }

    fn answer(self: *Shims, stream: net.Stream) Io.Cancelable!void {
        defer stream.close(self.io);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var in_buffer: [64 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &in_buffer);
        var out_buffer: [64 * 1024]u8 = undefined;
        var writer = stream.writer(self.io, &out_buffer);
        while (true) {
            const line = (reader.interface.takeDelimiter('\n') catch return) orelse return;
            const request = wire.readRequest(arena, line, nowhere) catch return;
            const outcome: protocol.core.Response.Outcome = switch (request.method) {
                .sandbox_check => |check| if (self.decider.decide(self.decider.ctx, arena, check)) |checked|
                    .{ .result = .{ .sandbox_check = checked } }
                else |_|
                    .{ .err = .{ .code = .busy } },
                else => .{ .err = .{ .code = .unsupported, .message = "the socket of the core offers sandbox_check only" } },
            };
            wire.writeMessage(&writer.interface, .{ .response = .{ .id = request.id, .outcome = outcome } }) catch return;
            writer.interface.flush() catch return;
        }
    }
};

/// The sink of a connection that is no UI.
const nowhere: protocol.Sink(protocol.core.Message) = .{ .ctx = undefined, .sendFn = drop };

fn drop(_: *anyopaque, _: protocol.core.Message) bool {
    return false;
}

extern "c" fn confstr(name: c_int, buffer: [*]u8, len: usize) usize;
const darwin_user_temp_dir = 65537;

/// The directory of this core's socket and shims, in `arena`: below
/// `$XDG_RUNTIME_DIR` on Linux, and below the per-user `$TMPDIR` on macOS.
pub fn rootPath(io: Io, arena: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    const pid = std.c.getpid();
    if (builtin.os.tag.isDarwin()) {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const temp = if (env.get("TMPDIR")) |dir| if (dir.len > 0) dir else null else null;
        const base = temp orelse base: {
            const len = confstr(darwin_user_temp_dir, &buffer, buffer.len);
            if (len == 0 or len > buffer.len) return error.NoTempDir;
            break :base buffer[0 .. len - 1];
        };
        var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const real = real_buffer[0..try Io.Dir.cwd().realPathFile(io, base, &real_buffer)];
        return std.fmt.allocPrint(arena, "{s}/jig/{d}", .{ real, pid });
    }
    if (env.get("XDG_RUNTIME_DIR")) |dir| if (dir.len > 0) {
        return std.fmt.allocPrint(arena, "{s}/jig/{d}", .{ dir, pid });
    };
    return std.fmt.allocPrint(arena, "/tmp/jig-{d}/{d}", .{ std.c.getuid(), pid });
}

/// What each command of the sandbox gets: the base with its rules joined in,
/// or a reason.
pub const Policies = struct {
    io: Io,
    /// The base specs of the sandbox.
    base: []const sandbox.Spec,
    commands: []const sandbox.Command,
    /// The places of the base, for the rules of a command.
    places: sandbox.Places,
    /// Where the shims are, which no command reaches.
    root: []const u8,
    bin: []const u8,
    /// The environment of the core, whose variables a command's rules can
    /// let through.
    env: *const std.process.Environ.Map,
    /// The variables of the base, which every command gets already.
    base_policy: *const sandbox.Policy,
    /// Runs the entries that are functions. Without one, such an entry denies.
    judge: ?Judge = null,
    /// Answers the entries that ask. Without one, such an entry denies.
    asker: ?Asker = null,

    /// `run`: the command is about to run, so a decision may wait for the
    /// config and ask the user. `query`: it waits for nothing, and an entry
    /// that asks answers `ask`.
    pub const Mode = enum { run, query };

    pub fn decider(self: *Policies) Decider {
        return .{ .ctx = self, .decide = decide };
    }

    fn decide(ctx: *anyopaque, arena: Allocator, request: Check) Error!Checked {
        const self: *Policies = @ptrCast(@alignCast(ctx));
        return self.answer(arena, request, .run);
    }

    /// The answer of a query, in `gpa`, for the core's own requests.
    pub fn check(ctx: *anyopaque, gpa: Allocator, request: Check) Error!Checked {
        const self: *Policies = @ptrCast(@alignCast(ctx));
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const checked = try self.answer(arena_state.allocator(), request, .query);
        const env = try gpa.alloc([]const u8, checked.env.len);
        var made: usize = 0;
        errdefer {
            for (env[0..made]) |pair| gpa.free(pair);
            gpa.free(env);
        }
        for (checked.env, env) |pair, *copy| {
            copy.* = try gpa.dupe(u8, pair);
            made += 1;
        }
        const path = try gpa.dupe(u8, checked.path);
        errdefer gpa.free(path);
        const profile = try gpa.dupe(u8, checked.profile);
        errdefer gpa.free(profile);
        return .{ .verdict = checked.verdict, .path = path, .profile = profile, .reason = try gpa.dupe(u8, checked.reason), .env = env };
    }

    /// What the command of `request` gets, in `arena`.
    pub fn answer(self: *const Policies, arena: Allocator, request: Check, mode: Mode) Error!Checked {
        const command = for (self.commands) |entry| {
            if (std.mem.eql(u8, entry.name, request.command)) break entry;
        } else return denied(arena, "the sandbox has no entry for {s}", .{request.command});
        const decision = switch (command.decision) {
            .function => |function| decision: {
                const judge = self.judge orelse return denied(arena, "nothing can decide for {s}", .{command.name});
                break :decision try judge.decide(judge.ctx, arena, function, request, mode == .run) orelse return error.Busy;
            },
            else => command.decision,
        };
        switch (decision) {
            .deny => |reason| return .{ .verdict = .deny, .reason = reason },
            .function => return denied(arena, "the function for {s} answered with a function", .{command.name}),
            .rules => |rules| return self.allowed(arena, command.name, rules, request.call),
            .ask => |rules| {
                var checked = try self.allowed(arena, command.name, rules, request.call);
                if (checked.verdict == .deny) return checked;
                if (mode == .query) {
                    checked.verdict = .ask;
                    return checked;
                }
                const line = try commandLine(arena, request);
                const asker = self.asker orelse return denied(arena, "no one can allow {s}", .{line});
                const here = std.mem.eql(u8, std.mem.trimEnd(u8, request.cwd, "/"), std.mem.trimEnd(u8, self.places.cwd, "/"));
                const question = if (here)
                    try std.fmt.allocPrint(arena, "Run {s}?", .{line})
                else
                    try std.fmt.allocPrint(arena, "Run {s} in {s}?", .{ line, request.cwd });
                if (!asker.ask(asker.ctx, question)) return denied(arena, "the user did not allow {s}", .{line});
                return checked;
            },
        }
    }

    /// The command `name` with `rules` joined into the base.
    fn allowed(self: *const Policies, arena: Allocator, name: []const u8, rules: sandbox.Spec, call: u64) Allocator.Error!Checked {
        const path = try find(self.io, arena, self.env.get("PATH") orelse "", name, self.bin) orelse
            return denied(arena, "{s}: command not found", .{name});
        var problems: std.ArrayList([]const u8) = .empty;
        var places = self.places;
        places.sealed = try std.mem.concat(arena, []const u8, &.{ self.places.sealed, &.{self.root} });
        var policy = try sandbox.buildFor(self.io, arena, self.base, rules, places, &problems);
        policy.hidden_sockets = &.{self.root};
        var env: std.ArrayList([]const u8) = .empty;
        for (self.env.keys(), self.env.values()) |variable, value| {
            if (!policy.passes(variable) or self.base_policy.passes(variable)) continue;
            try env.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ variable, value }));
        }
        var tag_buffer: [denials.max_tag]u8 = undefined;
        const profile = try sandbox.tagged(arena, try policy.profile(arena), denials.tag(&tag_buffer, std.c.getpid(), call));
        return .{ .verdict = .allow, .path = path, .profile = profile, .env = env.items };
    }

    /// Names the commands whose rules allow what the base denies.
    pub fn hints(self: *Policies) sandbox.Hints {
        return .{ .ctx = self, .may = may };
    }

    fn may(ctx: *anyopaque, arena: Allocator, access: sandbox.Access, path: []const u8) Allocator.Error![]const []const u8 {
        const self: *Policies = @ptrCast(@alignCast(ctx));
        var names: std.ArrayList([]const u8) = .empty;
        for (self.commands) |command| {
            // A function decides only at a run, so it has no rules to look at.
            const rules = switch (command.decision) {
                .rules, .ask => |rules| rules,
                .deny, .function => continue,
            };
            var problems: std.ArrayList([]const u8) = .empty;
            const policy = try sandbox.buildFor(self.io, arena, self.base, rules, self.places, &problems);
            if (policy.allows(access, path)) try names.append(arena, command.name);
        }
        return names.items;
    }
};

fn denied(arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!Checked {
    return .{ .verdict = .deny, .reason = try std.fmt.allocPrint(arena, format, args) };
}

/// The command and its arguments as a shell would read them.
fn commandLine(arena: Allocator, request: Check) Allocator.Error![]const u8 {
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, request.command);
    for (request.args) |arg| {
        try line.append(arena, ' ');
        const plain = arg.len > 0 and for (arg) |char| {
            if (!std.ascii.isAlphanumeric(char) and std.mem.indexOfScalar(u8, "-_./=:,+@%", char) == null) break false;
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

/// Removes the directories of cores that are no longer running.
fn removeStale(io: Io, gpa: Allocator, parent: []const u8) void {
    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        if (alive(pid)) continue;
        names.append(gpa, gpa.dupe(u8, entry.name) catch return) catch return;
    }
    for (names.items) |name| dir.deleteTree(io, name) catch {};
}

fn alive(pid: std.posix.pid_t) bool {
    std.posix.kill(pid, @fromBackingInt(0)) catch |err| return err == error.PermissionDenied;
    return true;
}

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

/// A copy of `from` at `to` that shares its blocks where the file system can.
fn clone(io: Io, gpa: Allocator, from: []const u8, to: []const u8) !void {
    if (builtin.os.tag.isDarwin()) {
        const source = try gpa.dupeSentinel(u8, from, 0);
        defer gpa.free(source);
        const target = try gpa.dupeSentinel(u8, to, 0);
        defer gpa.free(target);
        if (clonefile(source, target, 0) == 0) return;
    }
    try Io.Dir.cwd().copyFile(from, Io.Dir.cwd(), to, io, .{});
}

/// The first program named `name` in `path`, the value of PATH, outside
/// the directory `skip`. In `arena`.
pub fn find(io: Io, arena: Allocator, path: []const u8, name: []const u8, skip: ?[]const u8) Allocator.Error!?[]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        if (skip) |other| if (std.mem.eql(u8, dir, other)) continue;
        const candidate = try std.fs.path.join(arena, &.{ dir, name });
        Io.Dir.cwd().access(io, candidate, .{ .execute = true }) catch continue;
        return candidate;
    }
    return null;
}

extern "c" fn proc_pidpath(pid: c_int, buffer: [*]u8, size: u32) c_int;
extern "c" fn sandbox_check(pid: c_int, operation: ?[*:0]const u8, filter: c_int, ...) c_int;

/// The path of the running program as the kernel knows it, which the caller
/// of a program cannot choose as it can `argv[0]`. Null where jig cannot
/// learn it.
pub fn imagePath(buffer: []u8) ?[]const u8 {
    if (!builtin.os.tag.isDarwin()) return null;
    const len = proc_pidpath(std.c.getpid(), buffer.ptr, @intCast(buffer.len));
    if (len <= 0) return null;
    return buffer[0..@intCast(len)];
}

/// Whether the program at `image` is a shim: it is in the `bin` directory
/// of a core's shims, next to its socket.
pub fn isShim(io: Io, image: []const u8) bool {
    const bin = std.fs.path.dirname(image) orelse return false;
    if (!std.mem.eql(u8, std.fs.path.basename(bin), "bin")) return false;
    const root = std.fs.path.dirname(bin) orelse return false;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const socket = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ root, socket_name }) catch return false;
    Io.Dir.cwd().access(io, socket, .{}) catch return false;
    return true;
}

/// Runs the shim at `image`, with `args` from `argv[1]` on: asks the core and
/// runs what it answers, in the place of this process. Returns the exit
/// code when the command does not run.
pub fn run(io: Io, arena: Allocator, image: []const u8, args: []const []const u8, env: *std.process.Environ.Map, err: *Io.Writer) u8 {
    return runOrFail(io, arena, image, args, env, err) catch |failure| {
        err.print("jig: cannot run {s}: {t}\n", .{ std.fs.path.basename(image), failure }) catch {};
        err.flush() catch {};
        return 126;
    };
}

fn runOrFail(io: Io, arena: Allocator, image: []const u8, args: []const []const u8, env: *std.process.Environ.Map, err: *Io.Writer) !u8 {
    const name = std.fs.path.basename(image);
    const bin = std.fs.path.dirname(image).?;
    // A command inside a command that has its own sandbox runs in that sandbox.
    if (sandbox_check(std.c.getpid(), null, 0) == 1) {
        const path = try find(io, arena, env.get("PATH") orelse "", name, bin) orelse return error.CommandNotFound;
        return exec(io, arena, path, args, env);
    }

    const socket = try std.fs.path.join(arena, &.{ std.fs.path.dirname(bin).?, socket_name });
    const stream = try (try net.UnixAddress.init(socket)).connect(io);
    defer stream.close(io);
    var out_buffer: [64 * 1024]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buffer[0..try std.process.currentPath(io, &cwd_buffer)];
    const call = std.fmt.parseInt(u64, env.get(sandbox.call_variable) orelse "0", 10) catch 0;
    try wire.writeRequest(&writer.interface, .{ .id = 1, .method = .{ .sandbox_check = .{ .command = name, .args = args, .cwd = cwd, .call = call } } });
    try writer.interface.flush();

    var in_buffer: [64 * 1024]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    const line = (reader.interface.takeDelimiter('\n') catch return error.NoAnswer) orelse return error.NoAnswer;
    const message = try wire.readMessage(arena, line, .{ .of = checkOf });
    const checked = switch (message) {
        .response => |response| switch (response.outcome) {
            .result => |result| result.sandbox_check,
            .err => |failure| {
                try err.print("jig: cannot run {s}: {t}{s}{s}\n", .{ name, failure.code, if (failure.message.len == 0) "" else ": ", failure.message });
                try err.flush();
                return 126;
            },
        },
        else => return error.NoAnswer,
    };
    switch (checked.verdict) {
        .deny => {
            try err.print("jig: {s}\n", .{checked.reason});
            try err.flush();
            return 1;
        },
        .ask => {
            try err.print("jig: {s} runs only when the user allows it\n", .{name});
            try err.flush();
            return 1;
        },
        .allow => {
            try putAll(env, checked.env);
            var detail: []const u8 = "";
            const profile = try arena.dupeSentinel(u8, checked.profile, 0);
            sandbox.enter(profile, &detail) catch |failure| {
                try err.print("jig: cannot apply the sandbox of {s}: {s}{s}{t}\n", .{ name, detail, if (detail.len == 0) "" else ": ", failure });
                try err.flush();
                return 126;
            };
            return exec(io, arena, checked.path, args, env);
        },
    }
}

/// A shim sends one request: `sandbox_check`.
fn checkOf(_: ?*anyopaque, _: protocol.RequestId) ?std.meta.Tag(protocol.ui.Request.Method) {
    return .sandbox_check;
}

fn putAll(env: *std.process.Environ.Map, pairs: []const []const u8) !void {
    for (pairs) |pair| {
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        try env.put(pair[0..equals], pair[equals + 1 ..]);
    }
}

fn exec(io: Io, arena: Allocator, path: []const u8, args: []const []const u8, env: *const std.process.Environ.Map) !u8 {
    const argv = try arena.alloc([]const u8, args.len + 1);
    argv[0] = path;
    @memcpy(argv[1..], args);
    return std.process.replace(io, .{ .exe = .{ .explicit = .{ .dir = Io.Dir.cwd(), .path = path } }, .argv = argv, .environ_map = env });
}

const testing = std.testing;

test "find takes the first program in PATH outside the directory to skip" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "shims", "a", "b" }) |dir| {
        try tmp.dir.createDirPath(testing.io, dir);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ dir, "tool" }), .data = "", .flags = .{ .permissions = .executable_file } });
    }
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const shims = try std.fs.path.join(arena, &.{ root, "shims" });
    const path = try std.fmt.allocPrint(arena, "{s}:{s}/a:{s}/b", .{ shims, root, root });
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ root, "a/tool" }), (try find(testing.io, arena, path, "tool", shims)).?);
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ shims, "tool" }), (try find(testing.io, arena, path, "tool", null)).?);
    try testing.expectEqual(null, try find(testing.io, arena, path, "missing", shims));
}

test "an entry that asks runs only on a yes, and a function decides each run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "tool", "gate" }) |name| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "", .flags = .{ .permissions = .executable_file } });
    }
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", dir);

    const Fakes = struct {
        yes: bool = true,
        questions: std.ArrayList([]const u8) = .empty,
        busy: bool = false,

        fn ask(ctx: *anyopaque, question: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.questions.append(testing.allocator, testing.allocator.dupe(u8, question) catch unreachable) catch unreachable;
            return self.yes;
        }

        fn decide(ctx: *anyopaque, _: Allocator, function: u32, check: Check, wait: bool) Allocator.Error!?sandbox.Decision {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(function == 7);
            if (self.busy and !wait) return null;
            if (check.args.len > 0 and std.mem.eql(u8, check.args[0], "push")) return .{ .ask = .{} };
            return .{ .deny = "only push" };
        }
    };
    var fakes: Fakes = .{};
    defer {
        for (fakes.questions.items) |question| testing.allocator.free(question);
        fakes.questions.deinit(testing.allocator);
    }

    const base: []const sandbox.Spec = &.{.{}};
    const places: sandbox.Places = .{ .cwd = "/work" };
    var problems: std.ArrayList([]const u8) = .empty;
    const base_policy = try sandbox.build(testing.io, arena, base, places, &problems);
    var policies: Policies = .{
        .io = testing.io,
        .base = base,
        .commands = &.{ .{ .name = "tool", .decision = .{ .ask = .{} } }, .{ .name = "gate", .decision = .{ .function = 7 } } },
        .places = places,
        .root = "/nowhere",
        .bin = "/nowhere/bin",
        .env = &env,
        .base_policy = &base_policy,
    };

    const push: Check = .{ .command = "tool", .args = &.{ "push", "a b", "it's" }, .cwd = "/work" };
    try testing.expectEqualStrings("no one can allow tool push 'a b' 'it'\\''s'", (try policies.answer(arena, push, .run)).reason);

    policies.asker = .{ .ctx = &fakes, .ask = Fakes.ask };
    const allowed = try policies.answer(arena, push, .run);
    try testing.expectEqual(.allow, allowed.verdict);
    try testing.expect(std.mem.endsWith(u8, allowed.path, "/tool"));
    try testing.expectEqualStrings("Run tool push 'a b' 'it'\\''s'?", fakes.questions.items[0]);

    fakes.yes = false;
    const refused = try policies.answer(arena, .{ .command = "tool", .cwd = "/elsewhere" }, .run);
    try testing.expectEqual(.deny, refused.verdict);
    try testing.expectEqualStrings("the user did not allow tool", refused.reason);
    try testing.expectEqualStrings("Run tool in /elsewhere?", fakes.questions.items[1]);

    // A query asks no one: it says that the user decides.
    const queried = try policies.answer(arena, push, .query);
    try testing.expectEqual(.ask, queried.verdict);
    try testing.expect(std.mem.endsWith(u8, queried.path, "/tool"));
    try testing.expectEqual(@as(usize, 2), fakes.questions.items.len);

    try testing.expectEqualStrings("nothing can decide for gate", (try policies.answer(arena, .{ .command = "gate" }, .run)).reason);
    policies.judge = .{ .ctx = &fakes, .decide = Fakes.decide };
    try testing.expectEqualStrings("only push", (try policies.answer(arena, .{ .command = "gate", .args = &.{"pull"} }, .run)).reason);
    // What the function decides holds, also an ask.
    try testing.expectEqualStrings("the user did not allow gate push", (try policies.answer(arena, .{ .command = "gate", .args = &.{"push"}, .cwd = "/work" }, .run)).reason);
    fakes.busy = true;
    try testing.expectError(error.Busy, policies.answer(arena, .{ .command = "gate" }, .query));
}
