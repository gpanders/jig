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

/// The longest line, its newline included, that the core reads from a shim.
pub const max_line = 1024 * 1024;

pub const Check = protocol.ui.SandboxRun;
pub const Checked = protocol.core.Checked;

/// A flag that is set when no one waits for an answer any more.
pub const Abandoned = std.atomic.Value(bool);

/// Decides what a command gets. Called from any task, once for each run.
/// The answer is in `arena`.
pub const Decider = struct {
    ctx: *anyopaque,
    decide: *const fn (ctx: *anyopaque, arena: Allocator, check: Check, abandoned: *const Abandoned) Allocator.Error!Checked,
};

/// Runs the entries of `jig.sandbox.commands` that are functions.
pub const Judge = struct {
    ctx: *anyopaque,
    /// What the function `function` decides for `check`, in `arena`, and
    /// never another function. Null when the wait for the config is
    /// abandoned or canceled first.
    decide: *const fn (ctx: *anyopaque, arena: Allocator, function: u32, check: Check, abandoned: *const Abandoned) Allocator.Error!?sandbox.Decision,
};

/// Asks the user whether a command may run, and waits for the answer.
pub const Asker = struct {
    ctx: *anyopaque,
    /// True when the user allows it. A question that no one answers is a
    /// no, and so is a question that is `abandoned` before the answer.
    ask: *const fn (ctx: *anyopaque, question: []const u8, abandoned: *const Abandoned) bool,
};

/// A private directory and its copy of the program that launches commands.
pub const Runtime = struct {
    root: []const u8,
    launcher: [:0]const u8,

    pub fn create(io: Io, gpa: Allocator, arena: Allocator, env: *const std.process.Environ.Map, program: []const u8) !Runtime {
        const root = try rootPath(io, arena, env);
        const parent = std.fs.path.dirname(root).?;
        try ensurePrivateParent(io, parent);
        removeStale(io, gpa, parent);
        try Io.Dir.cwd().deleteTree(io, root);
        try Io.Dir.cwd().createDir(io, root, .fromMode(0o700));
        errdefer removeRoot(io, root);
        const launcher = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ root, sandbox.launcher_name }, 0);
        try clone(io, gpa, program, launcher);
        return .{ .root = root, .launcher = launcher };
    }
};

pub fn ensurePrivateParent(io: Io, parent: []const u8) !void {
    _ = try Io.Dir.cwd().createDirPathStatus(io, parent, .fromMode(0o700));
    try verifyPrivateDir(io, parent);
}

pub fn verifyPrivateDir(io: Io, path: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
    defer dir.close(io);
    if (builtin.os.tag == .linux) {
        var st: std.os.linux.Statx = undefined;
        if (std.c.statx(dir.handle, "", std.os.linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &st) != 0) {
            return error.Unexpected;
        }
        if (st.uid != std.c.getuid()) {
            return error.AccessDenied;
        }
        if ((st.mode & 0o077) != 0) {
            try dir.setPermissions(io, .fromMode(0o700));
        }
    } else if (builtin.os.tag != .windows) {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(dir.handle, &st) != 0) {
            return error.Unexpected;
        }
        if (st.uid != std.c.getuid()) {
            return error.AccessDenied;
        }
        if ((st.mode & 0o077) != 0) {
            try dir.setPermissions(io, .fromMode(0o700));
        }
    }
}

pub fn removeRoot(io: Io, root: []const u8) void {
    Io.Dir.cwd().deleteTree(io, root) catch {};
}

/// The shims of one core, and the socket that answers them.
pub const Shims = struct {
    gpa: Allocator,
    io: Io,
    /// The directory of the shims.
    bin: []const u8,
    server: net.Server,
    decider: Decider,
    accepting: ?Io.Future(void) = null,
    answering: Io.Group = .init,
    stopped: bool = false,

    /// Copies the pinned program for each shim in `bin` and answers the shims
    /// with `decider` until `stop`. The caller owns the runtime directory.
    pub fn create(gpa: Allocator, io: Io, runtime: Runtime, bin: []const u8, names: []const []const u8, decider: Decider) !*Shims {
        try Io.Dir.cwd().createDir(io, bin, .fromMode(0o700));
        errdefer removeRoot(io, bin);
        for (names) |name| {
            const shim = try std.fs.path.join(gpa, &.{ bin, name });
            defer gpa.free(shim);
            try clone(io, gpa, runtime.launcher, shim);
        }

        const socket = try std.fs.path.join(gpa, &.{ runtime.root, socket_name });
        defer gpa.free(socket);
        errdefer Io.Dir.cwd().deleteFile(io, socket) catch {};
        const address = try net.UnixAddress.init(socket);
        var server = try address.listen(io, .{});
        errdefer server.deinit(io);
        return serve(gpa, io, bin, server, decider);
    }

    fn serve(gpa: Allocator, io: Io, bin: []const u8, server: net.Server, decider: Decider) !*Shims {
        const self = try gpa.create(Shims);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .bin = bin, .server = server, .decider = decider };
        self.accepting = try io.concurrent(accept, .{self});
        return self;
    }

    /// Stops listening and ends the checks that wait, which a cancel ends.
    /// The decider must stay usable until then. Leaves the socket file. Can
    /// be called more than once.
    pub fn stop(self: *Shims) void {
        if (self.stopped) return;
        self.stopped = true;
        if (self.accepting) |*task| task.cancel(self.io);
        self.server.deinit(self.io);
        self.answering.cancel(self.io);
    }

    pub fn destroy(self: *Shims) void {
        self.stop();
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
        var in_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &in_buffer);
        const line = readLine(arena, &reader.interface) catch return;
        const request = wire.readRequest(arena, line, nowhere) catch return;
        var abandoned: Abandoned = .init(false);
        const outcome: protocol.core.Response.Outcome = switch (request.method) {
            .sandbox_run => |check| outcome: {
                // Without a watch, a dialog could wait for a shim that is gone.
                var watching = self.io.concurrent(watch, .{ &reader, &abandoned }) catch break :outcome .{ .err = .{ .code = .busy } };
                defer watching.cancel(self.io);
                break :outcome if (self.decider.decide(self.decider.ctx, arena, check, &abandoned)) |checked|
                    .{ .result = .{ .sandbox_run = checked } }
                else |_|
                    .{ .err = .{ .code = .busy } };
            },
            else => .{ .err = .{ .code = .unsupported, .message = "the socket of the core offers sandbox_run only" } },
        };
        if (abandoned.load(.acquire)) return;
        var out_buffer: [4096]u8 = undefined;
        var writer = stream.writer(self.io, &out_buffer);
        wire.writeMessage(&writer.interface, .{ .response = .{ .id = request.id, .outcome = outcome } }) catch return;
        writer.interface.flush() catch return;
    }

    /// Sets `abandoned` when the shim closes its end or sends more: it was
    /// killed, it timed out, or it is no shim.
    fn watch(reader: *net.Stream.Reader, abandoned: *Abandoned) void {
        _ = reader.interface.peekByte() catch |err| switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => if (reader.err) |failure| if (failure == error.Canceled) return,
        };
        abandoned.store(true, .release);
    }
};

/// One line from `reader` without its newline, in `arena`.
fn readLine(arena: Allocator, reader: *Io.Reader) error{ TooLarge, Disconnected, OutOfMemory }![]const u8 {
    var line: Io.Writer.Allocating = .init(arena);
    _ = reader.streamDelimiterLimit(&line.writer, '\n', .limited(max_line)) catch |err| return switch (err) {
        error.StreamTooLong => error.TooLarge,
        error.ReadFailed => error.Disconnected,
        error.WriteFailed => error.OutOfMemory,
    };
    _ = reader.takeByte() catch return error.Disconnected;
    return line.written();
}

/// The sink of a connection that is no UI.
const nowhere: protocol.Sink(protocol.core.Message) = .{ .ctx = undefined, .sendFn = drop };

fn drop(_: *anyopaque, _: protocol.core.Message) bool {
    return false;
}

extern "c" fn confstr(name: c_int, buffer: [*]u8, len: usize) usize;
const darwin_user_temp_dir = 65537;

/// The private runtime directory of this core, in `arena`: below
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
        return std.fmt.allocPrint(arena, "{s}/jig-{d}/{d}", .{ real, std.c.getuid(), pid });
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

    pub fn decider(self: *Policies) Decider {
        return .{ .ctx = self, .decide = decide };
    }

    fn decide(ctx: *anyopaque, arena: Allocator, request: Check, abandoned: *const Abandoned) Allocator.Error!Checked {
        const self: *Policies = @ptrCast(@alignCast(ctx));
        return self.answer(arena, request, abandoned);
    }

    /// What the command of `request` gets, in `arena`. The decision may wait
    /// for the config and ask the user, until `abandoned` is set.
    pub fn answer(self: *const Policies, arena: Allocator, request: Check, abandoned: *const Abandoned) Allocator.Error!Checked {
        const command = for (self.commands) |entry| {
            if (std.mem.eql(u8, entry.name, request.command)) break entry;
        } else return denied(arena, "the sandbox has no entry for {s}", .{request.command});
        const decision = switch (command.decision) {
            .function => |function| decision: {
                const judge = self.judge orelse return denied(arena, "nothing can decide for {s}", .{command.name});
                break :decision try judge.decide(judge.ctx, arena, function, request, abandoned) orelse
                    return denied(arena, "{s} ended before jig decided", .{command.name});
            },
            else => command.decision,
        };
        switch (decision) {
            .deny => |reason| return .{ .verdict = .deny, .reason = reason },
            .function => return denied(arena, "the function for {s} answered with a function", .{command.name}),
            .rules => |rules| return self.allowed(arena, command.name, rules, request.call),
            .ask => |rules| {
                const checked = try self.allowed(arena, command.name, rules, request.call);
                if (checked.verdict == .deny) return checked;
                const line = try commandLine(arena, request);
                const asker = self.asker orelse return denied(arena, "no one can allow {s}", .{line});

                const here = std.mem.eql(u8, std.mem.trimEnd(u8, request.cwd, "/"), std.mem.trimEnd(u8, self.places.cwd, "/"));
                const question = if (here)
                    try std.fmt.allocPrint(arena, "Run {s}?", .{line})
                else
                    try std.fmt.allocPrint(arena, "Run {s} in {s}?", .{ line, request.cwd });
                const yes = !abandoned.load(.acquire) and asker.ask(asker.ctx, question, abandoned);
                // A yes after the command ended allows nothing.
                if (abandoned.load(.acquire)) return denied(arena, "{s} ended before the user allowed it", .{command.name});
                if (!yes) return denied(arena, "the user did not allow {s}", .{line});
                return checked;
            },
        }
    }

    /// The command `name` with `rules` joined into the base.
    fn allowed(self: *const Policies, arena: Allocator, name: []const u8, rules: sandbox.Spec, call: u64) Allocator.Error!Checked {
        const path = try find(self.io, arena, self.env.get("PATH") orelse "", name, self.bin) orelse
            return denied(arena, "{s}: command not found", .{name});
        var problems: std.ArrayList([]const u8) = .empty;
        var policy = try sandbox.buildFor(self.io, arena, self.base, rules, self.places, &problems);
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
pub fn removeStale(io: Io, gpa: Allocator, parent: []const u8) void {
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
    if (comptime builtin.os.tag.isDarwin()) {
        if (sandbox_check(std.c.getpid(), null, 0) == 1) {
            const path = try find(io, arena, env.get("PATH") orelse "", name, bin) orelse return error.CommandNotFound;
            return exec(io, arena, path, args, env);
        }
    }

    const socket = try std.fs.path.join(arena, &.{ std.fs.path.dirname(bin).?, socket_name });
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buffer[0..try std.process.currentPath(io, &cwd_buffer)];
    const call = std.fmt.parseInt(u64, env.get(sandbox.call_variable) orelse "0", 10) catch 0;
    const outcome = ask(io, arena, socket, .{ .command = name, .args = args, .cwd = cwd, .call = call }) catch |failure| {
        if (failure != error.NoAnswer) return failure;
        try err.print("jig: cannot run {s}: the core did not answer\n", .{name});
        try err.flush();
        return 126;
    };
    const checked = switch (outcome) {
        .result => |result| result.sandbox_run,
        .err => |failure| {
            try err.print("jig: cannot run {s}: {t}{s}{s}\n", .{ name, failure.code, if (failure.message.len == 0) "" else ": ", failure.message });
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
                try err.print("jig: cannot apply the sandbox of {s}: {s}{s}{t}\n", .{ name, detail, if (detail.len == 0) "" else ": ", failure });
                try err.flush();
                return 126;
            };
            return exec(io, arena, checked.path, args, env);
        },
    }
}

/// Asks the core at `socket` about `check`, and returns the outcome, in
/// `arena`.
fn ask(io: Io, arena: Allocator, socket: []const u8, check: Check) !protocol.core.Response.Outcome {
    const stream = try (try net.UnixAddress.init(socket)).connect(io);
    defer stream.close(io);
    var out_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    wire.writeRequest(&writer.interface, .{ .id = 1, .from = nowhere, .method = .{ .sandbox_run = check } }) catch return error.NoAnswer;
    writer.interface.flush() catch return error.NoAnswer;

    var in_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var answer: Io.Writer.Allocating = .init(arena);
    _ = reader.interface.streamDelimiter(&answer.writer, '\n') catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => error.NoAnswer,
    };
    const line = answer.written();
    return switch (try wire.readMessage(arena, line, .{ .of = checkOf })) {
        .response => |response| response.outcome,
        else => error.NoAnswer,
    };
}

/// A shim sends one request: `sandbox_run`.
fn checkOf(_: ?*anyopaque, _: protocol.RequestId) ?std.meta.Tag(protocol.ui.Request.Method) {
    return .sandbox_run;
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

test "shim ask entries run only on approval and respect abandonment" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tool", .data = "", .flags = .{ .permissions = .executable_file } });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", dir);

    const Fakes = struct {
        yes: bool = true,
        questions: std.ArrayList([]const u8) = .empty,
        abandon: ?*Abandoned = null,

        fn ask(ctx: *anyopaque, question: []const u8, _: *const Abandoned) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.abandon) |flag| flag.store(true, .release);
            self.questions.append(testing.allocator, testing.allocator.dupe(u8, question) catch unreachable) catch unreachable;
            return self.yes;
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
        .commands = &.{.{ .name = "tool", .decision = .{ .ask = .{} } }},
        .places = places,
        .root = "/nowhere",
        .bin = "/nowhere/bin",
        .env = &env,
        .base_policy = &base_policy,
    };

    var live: Abandoned = .init(false);
    const running = &live;
    const push: Check = .{ .command = "tool", .args = &.{ "push", "a b", "it's" }, .cwd = "/work" };
    try testing.expectEqualStrings("no one can allow tool push 'a b' 'it'\\''s'", (try policies.answer(arena, push, running)).reason);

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
    var gone: Abandoned = .init(true);
    try testing.expectEqualStrings("tool ended before the user allowed it", (try policies.answer(arena, .{ .command = "tool" }, &gone)).reason);
    try testing.expectEqual(@as(usize, 2), fakes.questions.items.len);
    var ending: Abandoned = .init(false);
    fakes.abandon = &ending;
    try testing.expectEqualStrings("tool ended before the user allowed it", (try policies.answer(arena, .{ .command = "tool" }, &ending)).reason);
    try testing.expectEqual(@as(usize, 3), fakes.questions.items.len);
}

test "shim function entries decide each run dynamically" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "gate", .data = "", .flags = .{ .permissions = .executable_file } });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", dir);

    const Fakes = struct {
        fn ask(_: *anyopaque, _: []const u8, _: *const Abandoned) bool {
            return false;
        }

        fn decide(_: *anyopaque, _: Allocator, function: u32, check: Check, _: *const Abandoned) Allocator.Error!?sandbox.Decision {
            std.debug.assert(function == 7);
            if (check.args.len > 0 and std.mem.eql(u8, check.args[0], "push")) return .{ .ask = .{} };
            return .{ .deny = "only push" };
        }
    };
    var fakes: Fakes = .{};

    const base: []const sandbox.Spec = &.{.{}};
    const places: sandbox.Places = .{ .cwd = "/work" };
    var problems: std.ArrayList([]const u8) = .empty;
    const base_policy = try sandbox.build(testing.io, arena, base, places, &problems);
    var policies: Policies = .{
        .io = testing.io,
        .base = base,
        .commands = &.{.{ .name = "gate", .decision = .{ .function = 7 } }},
        .places = places,
        .root = "/nowhere",
        .bin = "/nowhere/bin",
        .env = &env,
        .base_policy = &base_policy,
        .asker = .{ .ctx = &fakes, .ask = Fakes.ask },
    };

    var live: Abandoned = .init(false);
    try testing.expectEqualStrings("nothing can decide for gate", (try policies.answer(arena, .{ .command = "gate" }, &live)).reason);
    policies.judge = .{ .ctx = &fakes, .decide = Fakes.decide };
    try testing.expectEqualStrings("only push", (try policies.answer(arena, .{ .command = "gate", .args = &.{"pull"} }, &live)).reason);
    try testing.expectEqualStrings("the user did not allow gate push", (try policies.answer(arena, .{ .command = "gate", .args = &.{"push"}, .cwd = "/work" }, &live)).reason);
}

/// A core's socket in a test directory, with a decider that records the
/// checks and allows each with `env`.
const TestCore = struct {
    tmp: std.testing.TmpDir,
    shims: *Shims,
    socket: []const u8,
    env: []const []const u8 = &.{},
    args: std.atomic.Value(usize) = .init(0),
    calls: std.atomic.Value(usize) = .init(0),
    /// Whether a check waits until it is abandoned.
    wait: bool = false,
    abandoned: Io.Event = .unset,

    fn init(self: *TestCore, arena: Allocator) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}), .shims = undefined, .socket = undefined };
        errdefer self.tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const root = try arena.dupe(u8, buffer[0..try self.tmp.dir.realPath(testing.io, &buffer)]);
        self.socket = try std.fs.path.join(arena, &.{ root, socket_name });
        const runtime: Runtime = .{ .root = root, .launcher = "" };
        self.shims = try Shims.create(testing.allocator, testing.io, runtime, try std.fs.path.join(arena, &.{ root, "bin" }), &.{}, .{ .ctx = self, .decide = decide });
    }

    fn deinit(self: *TestCore) void {
        self.shims.destroy();
        self.tmp.cleanup();
    }

    fn decide(ctx: *anyopaque, _: Allocator, check: Check, abandoned: *const Abandoned) Allocator.Error!Checked {
        const self: *TestCore = @ptrCast(@alignCast(ctx));
        var total: usize = 0;
        for (check.args) |arg| total += arg.len;
        self.args.store(total, .release);
        _ = self.calls.fetchAdd(1, .acq_rel);
        if (self.wait) {
            while (!abandoned.load(.acquire)) Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch return .{ .verdict = .deny };
            self.abandoned.set(testing.io);
        }
        return .{ .verdict = .allow, .path = "/bin/true", .env = self.env };
    }
};

/// Sends `line` to the socket and returns the line that answers it, or null
/// when the core closes the connection without an answer.
fn sendRaw(arena: Allocator, socket: []const u8, line: []const u8) !?[]const u8 {
    const io = testing.io;
    const stream = try (try net.UnixAddress.init(socket)).connect(io);
    defer stream.close(io);
    var out_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    writer.interface.writeAll(line) catch {};
    writer.interface.flush() catch {};
    var in_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var answer: Io.Writer.Allocating = .init(arena);
    _ = reader.interface.streamDelimiterLimit(&answer.writer, '\n', .limited(4 << 20)) catch return null;
    _ = reader.interface.takeByte() catch return null;
    return answer.written();
}

fn checkLine(arena: Allocator, arg_len: usize) ![]const u8 {
    const arg = try arena.alloc(u8, arg_len);
    @memset(arg, 'a');
    var line: Io.Writer.Allocating = .init(arena);
    try wire.writeRequest(&line.writer, .{ .id = 1, .from = nowhere, .method = .{ .sandbox_run = .{ .command = "tool", .args = &.{arg} } } });
    return line.written();
}

test "the socket of the core answers a line of up to 1 MiB and closes on a longer one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var core: TestCore = undefined;
    try core.init(arena);
    defer core.deinit();

    const large = (try sendRaw(arena, core.socket, try checkLine(arena, 200 * 1024))).?;
    try testing.expectEqual(.allow, (try wire.readMessage(arena, large, .{ .of = checkOf })).response.outcome.result.sandbox_run.verdict);
    try testing.expectEqual(200 * 1024, core.args.load(.acquire));

    try testing.expectEqual(null, try sendRaw(arena, core.socket, try checkLine(arena, max_line)));
    try testing.expectEqual(1, core.calls.load(.acquire));
}

test "a line from a shim is at most 1 MiB with its newline" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try arena.alloc(u8, max_line + 1);
    @memset(text, 'a');
    for ([_]struct { usize, bool }{ .{ 200 * 1024, true }, .{ max_line - 1, true }, .{ max_line, false } }) |case| {
        text[case[0]] = '\n';
        var reader: Io.Reader = .fixed(text[0 .. case[0] + 1]);
        if (case[1]) {
            try testing.expectEqual(case[0], (try readLine(arena, &reader)).len);
        } else {
            try testing.expectError(error.TooLarge, readLine(arena, &reader));
        }
        text[case[0]] = 'a';
    }
    for ([_][]const u8{ "", "{\"id\":1" }) |cut| {
        var reader: Io.Reader = .fixed(cut);
        try testing.expectError(error.Disconnected, readLine(arena, &reader));
    }
}

test "a check whose shim ends or sends more is abandoned" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var core: TestCore = undefined;
    try core.init(arena);
    defer core.deinit();
    core.wait = true;

    for ([_]bool{ true, false }, 1..) |ends, round| {
        core.abandoned.reset();
        const stream = try (try net.UnixAddress.init(core.socket)).connect(testing.io);
        defer stream.close(testing.io);
        var buffer: [4096]u8 = undefined;
        var writer = stream.writer(testing.io, &buffer);
        try writer.interface.writeAll(try checkLine(arena, 1));
        try writer.interface.flush();
        while (core.calls.load(.acquire) < round) try Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        if (ends) {
            try stream.shutdown(testing.io, .send);
        } else {
            try writer.interface.writeAll("x");
            try writer.interface.flush();
        }
        try core.abandoned.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    }
}

test "stop ends the checks that wait" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const Waiter = struct {
        entered: Io.Event = .unset,

        /// Waits as a dialog does, until a cancel ends the wait.
        fn decide(ctx: *anyopaque, _: Allocator, _: Check, _: *const Abandoned) Allocator.Error!Checked {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entered.set(testing.io);
            while (true) Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch return .{ .verdict = .deny };
        }
    };
    var waiter: Waiter = .{};
    const address = try net.IpAddress.parseIp4("127.0.0.1", 0);
    const server = try address.listen(io, .{});
    const set = try Shims.serve(testing.allocator, io, "", server, .{ .ctx = &waiter, .decide = Waiter.decide });
    defer set.destroy();

    const stream = try server.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(try checkLine(arena, 1));
    try writer.interface.flush();
    try waiter.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    set.stop();
}

test "a shim reports a missing answer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const socket = try std.fs.path.join(arena, &.{ path_buffer[0..try tmp.dir.realPath(io, &path_buffer)], socket_name });
    var server = try (try net.UnixAddress.init(socket)).listen(io, .{});
    defer server.deinit(io);

    const Answer = struct {
        fn once(listening: *net.Server, line: []const u8) !void {
            const stream = try listening.accept(testing.io);
            defer stream.close(testing.io);
            var in_buffer: [4096]u8 = undefined;
            var reader = stream.reader(testing.io, &in_buffer);
            _ = try reader.interface.discardDelimiterInclusive('\n');
            var out_buffer: [4096]u8 = undefined;
            var writer = stream.writer(testing.io, &out_buffer);
            try writer.interface.writeAll(line);
            try writer.interface.flush();
        }
    };
    var answering = try io.concurrent(Answer.once, .{ &server, "" });
    const asked = ask(io, arena, socket, .{ .command = "tool" });
    answering.cancel(io) catch {};
    try testing.expectError(error.NoAnswer, asked);
}
