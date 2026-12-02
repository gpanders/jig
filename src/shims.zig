//! Shims: copies of the `jig` binary for each command in `jig.sandbox.commands`,
//! placed first on PATH. The sandbox allows shims to run outside itself. Each
//! shim queries the core over its private socket and either execs the real
//! command under its own sandbox profile or exits with a denial reason. UIs
//! connect to the same socket.

const std = @import("std");
const builtin = @import("builtin");

const protocol = @import("protocol.zig");
const sandbox = @import("sandbox.zig");
const denials = @import("denials.zig");
const wire = @import("wire.zig");
const Latch = @import("Latch.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;

pub const socket_name = "sock";
const pid_name = "pid";

/// A Unix socket address for `path`, checking the platform's `sun_path` limit
/// so macOS returns `error.NameTooLong` instead of panicking in `std.Io`.
pub fn unixAddress(path: []const u8) net.UnixAddress.InitError!net.UnixAddress {
    const max = if (builtin.os.tag.isDarwin()) 104 else net.UnixAddress.max_len;
    if (path.len >= max) return error.NameTooLong;
    return net.UnixAddress.init(path);
}

/// Maximum request line length (including newline) read from a shim.
pub const max_line = 1024 * 1024;

pub const Check = protocol.SandboxRun;
pub const Checked = protocol.Checked;

/// Set when the waiting shim disconnects or is no longer listening.
pub const Abandoned = Latch;

/// Policy decision callback for a command run. Callable from any task once per
/// run; allocates the result in `arena`.
pub const Decider = struct {
    ctx: *anyopaque,
    decide: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        check: Check,
        abandoned: *const Abandoned,
    ) Allocator.Error!Checked,
};

/// Evaluates function-valued entries in `jig.sandbox.commands`.
pub const Judge = struct {
    ctx: *anyopaque,
    /// Runs the Lua decision callback `function` for `check` (allocating in
    /// `arena`). Returns null if abandoned or canceled while waiting.
    decide: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        function: u32,
        check: Check,
        abandoned: *const Abandoned,
    ) Allocator.Error!?sandbox.Decision,
};

/// Prompts the user to approve or deny a command run.
pub const Asker = struct {
    ctx: *anyopaque,
    /// Returns true if allowed. Returns false if unanswered or if a latch in
    /// `ends` is set before a response arrives.
    ask: *const fn (ctx: *anyopaque, question: []const u8, ends: []const *const Latch) bool,
};

/// Private runtime directory, with a pinned copy of the launcher binary
/// when commands run in a sandbox.
pub const Runtime = struct {
    root: []const u8,
    launcher: ?[:0]const u8 = null,

    /// Makes the runtime directory for session `id` and writes the `pid` file.
    /// Pins `program` as the launcher when set.
    pub fn create(
        gpa: Allocator,
        arena: Allocator,
        io: Io,
        env: *const std.process.Environ.Map,
        id: []const u8,
        program: ?[]const u8,
    ) !Runtime {
        if (!isSafeName(id)) return error.InvalidName;
        const parent = try runtimeParent(arena, io, env);
        try ensurePrivateParent(io, parent);
        removeStale(gpa, io, parent);
        const root = try Io.Dir.path.join(arena, &.{ parent, id });
        const sock = try Io.Dir.path.join(arena, &.{ root, socket_name });
        if (socketAccepts(io, sock)) return error.AddressInUse;
        try Io.Dir.cwd().deleteTree(io, root);
        try Io.Dir.cwd().createDir(io, root, .fromMode(0o700));
        errdefer removeRoot(io, root);
        try writePid(io, root, std.c.getpid());
        const path = program orelse return .{ .root = root };
        const launcher = try arena.printSentinel("{s}/{s}", .{ root, sandbox.launcher_name }, 0);
        try clone(gpa, io, path, launcher);
        return .{ .root = root, .launcher = launcher };
    }
};

/// Atomically writes `pid` to `<root>/pid` with mode 0600.
pub fn writePid(io: Io, root: []const u8, pid: std.c.pid_t) !void {
    var data_buf: [32]u8 = undefined;
    const data = try std.mem.print(&data_buf, "{d}", .{pid});
    var temp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const temp = try std.mem.print(&temp_buf, "{s}/{s}.new", .{ root, pid_name });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = temp,
        .data = data,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    // ziglint-ignore: Z026
    errdefer Io.Dir.cwd().deleteFile(io, temp) catch {};
    var final_buf: [std.fs.max_path_bytes]u8 = undefined;
    const final = try std.mem.print(&final_buf, "{s}/{s}", .{ root, pid_name });
    try Io.Dir.rename(.cwd(), temp, .cwd(), final, io);
}

/// Reads the positive process ID from `<root>/pid`, or returns null if missing or invalid.
pub fn readPid(io: Io, root: []const u8) ?u32 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/{s}", .{ root, pid_name }) catch return null;
    var data_buf: [32]u8 = undefined;
    const raw = Io.Dir.cwd().readFile(io, path, &data_buf) catch return null;
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const pid = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (pid == 0) null else pid;
}

/// Returns whether a listening server accepts a connection on Unix socket `path`.
fn socketAccepts(io: Io, path: []const u8) bool {
    const address = unixAddress(path) catch return false;
    const stream = address.connect(io) catch return false;
    stream.close(io);
    return true;
}

pub fn isSafeName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.findScalar(u8, name, '/') == null;
}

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
    } else {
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
    // ziglint-ignore: Z026
    Io.Dir.cwd().deleteTree(io, root) catch {};
}

/// The shims of one core and the policy that answers them.
pub const Shims = struct {
    gpa: Allocator,
    /// The directory of the shims.
    bin: []const u8,
    decider: Decider,

    /// Copies the pinned program for each shim in `bin`. The caller owns
    /// the runtime directory.
    pub fn create(
        gpa: Allocator,
        io: Io,
        runtime: Runtime,
        bin: []const u8,
        names: []const []const u8,
        decider: Decider,
    ) !*Shims {
        try Io.Dir.cwd().createDir(io, bin, .fromMode(0o700));
        errdefer removeRoot(io, bin);
        for (names) |name| {
            const shim = try Io.Dir.path.join(gpa, &.{ bin, name });
            defer gpa.free(shim);
            try clone(gpa, io, runtime.launcher.?, shim);
        }
        const self = try gpa.create(Shims);
        self.* = .{ .gpa = gpa, .bin = bin, .decider = decider };
        return self;
    }

    pub fn destroy(self: *Shims) void {
        self.gpa.destroy(self);
    }
};

/// Serves a client of the UI protocol on the core's socket.
pub const Ui = struct {
    ctx: *anyopaque,
    /// Serves the client until it ends. `first` is the line that it sent
    /// first. Does not close `stream`.
    serve: *const fn (
        ctx: *anyopaque,
        first: []const u8,
        stream: net.Stream,
        reader: *net.Stream.Reader,
    ) Io.Cancelable!void,
};

/// The core's socket, `sock` in the runtime directory. A client whose
/// first request is `sandbox_run` is a shim. Any other client is a UI.
pub const Socket = struct {
    gpa: Allocator,
    io: Io,
    server: net.Server,
    /// Answers the shims. Null when no command has rules.
    decider: ?Decider,
    ui: ?Ui,
    accepting: ?Io.Future(void) = null,
    answering: Io.Group = .init,
    stopped: bool = false,

    /// Listens in the runtime directory `root` until `stop`.
    pub fn listen(gpa: Allocator, io: Io, root: []const u8, decider: ?Decider, ui: ?Ui) !*Socket {
        const path = try Io.Dir.path.join(gpa, &.{ root, socket_name });
        defer gpa.free(path);
        const address = try unixAddress(path);
        var server = try address.listen(io, .{});
        errdefer {
            server.deinit(io);
            // ziglint-ignore: Z026
            Io.Dir.cwd().deleteFile(io, path) catch {};
        }
        return serve(gpa, io, server, decider, ui);
    }

    fn serve(gpa: Allocator, io: Io, server: net.Server, decider: ?Decider, ui: ?Ui) !*Socket {
        const self = try gpa.create(Socket);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .server = server, .decider = decider, .ui = ui };
        self.accepting = try io.concurrent(accept, .{self});
        return self;
    }

    /// Stops listening, cancels in-flight checks and ends the UI clients.
    /// `decider` and `ui` must remain valid until `stop` returns. Leaves
    /// the socket file on disk. Idempotent.
    pub fn stop(self: *Socket) void {
        if (self.stopped) return;
        self.stopped = true;
        if (self.accepting) |*task| task.cancel(self.io);
        self.server.deinit(self.io);
        self.answering.cancel(self.io);
    }

    pub fn destroy(self: *Socket) void {
        self.stop();
        self.gpa.destroy(self);
    }

    fn accept(self: *Socket) void {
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

    fn answer(self: *Socket, stream: net.Stream) Io.Cancelable!void {
        defer stream.close(self.io);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var in_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &in_buffer);
        const line = readLine(arena, &reader.interface) catch return;
        const request = wire.readRequest(arena, line) catch return;
        if (request.method != .sandbox_run) if (self.ui) |ui| return ui.serve(ui.ctx, line, stream, &reader);
        var abandoned: Abandoned = .{};
        const outcome: protocol.Response.Outcome = switch (request.method) {
            .sandbox_run => |check| outcome: {
                const decider = self.decider orelse break :outcome .{
                    .err = .{ .code = .unsupported, .message = "no command of the core has rules" },
                };
                // Watch the socket so a confirmation dialog unblocks if the shim dies.
                var watching = self.io.concurrent(
                    watch,
                    .{ self.io, &reader, &abandoned },
                ) catch break :outcome .{ .err = .{ .code = .busy } };
                defer watching.cancel(self.io);
                break :outcome if (decider.decide(decider.ctx, arena, check, &abandoned)) |checked|
                    .{ .result = .{ .sandbox_run = checked } }
                else |_|
                    .{ .err = .{ .code = .busy } };
            },
            else => .{ .err = .{ .code = .unsupported, .message = "the socket of the core offers sandbox_run only" } },
        };
        if (abandoned.isSet()) return;
        var out_buffer: [4096]u8 = undefined;
        var writer = stream.writer(self.io, &out_buffer);
        wire.writeMessage(&writer.interface, .{ .response = .{ .id = request.id, .outcome = outcome } }) catch return;
        writer.interface.flush() catch return;
    }

    /// Sets `abandoned` if the shim closes its socket or sends unexpected bytes.
    fn watch(io: Io, reader: *net.Stream.Reader, abandoned: *Abandoned) void {
        _ = reader.interface.peekByte() catch |err| switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => if (reader.err) |failure| if (failure == error.Canceled) return,
        };
        abandoned.set(io);
    }
};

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

extern "c" fn confstr(name: c_int, buffer: [*]u8, len: usize) usize;
const darwin_user_temp_dir = 65537;

/// Shared parent directory for all runtime directories (in `arena`):
/// `$TMPDIR/jig` on macOS (or `jig-<uid>` under `/tmp`), and
/// `$XDG_RUNTIME_DIR/jig` or `/tmp/jig-<uid>` on Linux.
pub fn runtimeParent(arena: Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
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
        if (std.mem.eql(u8, real, "/tmp") or std.mem.eql(u8, real, "/private/tmp")) {
            return arena.print("{s}/jig-{d}", .{ real, std.c.getuid() });
        }
        return arena.print("{s}/jig", .{real});
    }
    if (env.get("XDG_RUNTIME_DIR")) |dir| if (dir.len > 0) {
        const trimmed = std.mem.trimEnd(u8, dir, "/");
        return arena.print("{s}/jig", .{trimmed});
    };
    return arena.print("/tmp/jig-{d}", .{std.c.getuid()});
}

/// Private runtime directory for session `id` (in `arena`).
pub fn rootPath(arena: Allocator, io: Io, env: *const std.process.Environ.Map, id: []const u8) ![]const u8 {
    if (!isSafeName(id)) return error.InvalidName;
    const parent = try runtimeParent(arena, io, env);
    return Io.Dir.path.join(arena, &.{ parent, id });
}

/// Evaluates per-command sandbox policies against base rules.
pub const Policies = struct {
    io: Io,
    base: []const sandbox.Spec,
    commands: []const sandbox.Command,
    places: sandbox.Places,
    /// Shim runtime root directory, hidden from all sandboxed commands.
    root: []const u8,
    bin: []const u8,
    env: *const std.process.Environ.Map,
    base_policy: *sandbox.Policy,
    /// Evaluates function-valued command entries. Null denies them.
    judge: ?Judge = null,
    /// Prompts for `ask` command entries. Null denies them.
    asker: ?Asker = null,
    /// Ends a command's prompt when its bash call ends. Null leaves the
    /// prompt open until the command ends.
    calls: ?*sandbox.Calls = null,

    /// Where the relative patterns of `request` start: the place of its
    /// call, or the directory where it runs when no running call matches.
    fn placesOf(self: *Policies, request: Check) sandbox.Places {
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

    pub fn decider(self: *Policies) Decider {
        return .{ .ctx = self, .decide = decide };
    }

    fn decide(ctx: *anyopaque, arena: Allocator, request: Check, abandoned: *const Abandoned) Allocator.Error!Checked {
        const self: *Policies = @ptrCast(@alignCast(ctx));
        return self.answer(arena, request, abandoned);
    }

    /// Resolves the verdict and profile for `request` in `arena`. May wait on
    /// config callbacks or user confirmation until `abandoned` is set.
    pub fn answer(
        self: *Policies,
        arena: Allocator,
        request: Check,
        abandoned: *const Abandoned,
    ) Allocator.Error!Checked {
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
                    asker.ask(asker.ctx, question, &.{ abandoned, &call_ended });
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
        request: Check,
    ) Allocator.Error!Checked {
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
        const here = places orelse self.places;
        var names: std.ArrayList([]const u8) = .empty;
        for (self.commands) |command| {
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
) Allocator.Error!Checked {
    return .{ .verdict = .deny, .reason = try arena.print(format, args) };
}

/// The command and its arguments as a shell would read them.
fn commandLine(arena: Allocator, request: Check) Allocator.Error![]const u8 {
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

const remove_batch_max = 256;

/// Removes runtime directories left behind by dead core or UI processes.
pub fn removeStale(gpa: Allocator, io: Io, parent: []const u8) void {
    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var entries = dir.iterate();
    while (names.items.len < remove_batch_max) {
        const entry = (entries.next(io) catch null) orelse break;
        if (entry.kind != .directory and entry.kind != .unknown) continue;
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const sub = std.mem.print(&dir_buf, "{s}/{s}", .{ parent, entry.name }) catch continue;
        if (isLiveRuntimeDir(io, sub)) continue;
        const copy = gpa.dupe(u8, entry.name) catch return;
        names.append(gpa, copy) catch {
            gpa.free(copy);
            return;
        };
    }
    // ziglint-ignore: Z026
    for (names.items) |name| dir.deleteTree(io, name) catch {};
}

/// Removes session runtime directories owned by this process (left across `execve`).
pub fn removeOwned(gpa: Allocator, io: Io, parent: []const u8) void {
    const self_pid = std.math.cast(u32, std.c.getpid()) orelse return;
    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var entries = dir.iterate();
    while (names.items.len < remove_batch_max) {
        const entry = (entries.next(io) catch null) orelse break;
        if (entry.kind != .directory and entry.kind != .unknown) continue;
        if (std.mem.startsWith(u8, entry.name, "ui-")) continue;
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const sub = std.mem.print(&dir_buf, "{s}/{s}", .{ parent, entry.name }) catch continue;
        if (readPid(io, sub) != self_pid) continue;
        const copy = gpa.dupe(u8, entry.name) catch return;
        names.append(gpa, copy) catch {
            gpa.free(copy);
            return;
        };
    }
    // ziglint-ignore: Z026
    for (names.items) |name| dir.deleteTree(io, name) catch {};
}

fn isLiveRuntimeDir(io: Io, dir_path: []const u8) bool {
    var sock_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sock = std.mem.print(&sock_buf, "{s}/{s}", .{ dir_path, socket_name }) catch return true;
    if (Io.Dir.cwd().access(io, sock, .{})) |_| {
        return socketAccepts(io, sock);
    } else |_| {}
    const pid_u32 = readPid(io, dir_path) orelse return false;
    const pid = std.math.cast(std.c.pid_t, pid_u32) orelse return false;
    return alive(pid);
}

/// A live core discovered under the runtime parent directory.
pub const LiveCore = struct {
    id: []const u8,
    socket: []const u8,
};

/// Lists all live cores under `parent` whose socket accepts connections.
pub fn liveCores(arena: Allocator, io: Io, parent: []const u8) Allocator.Error![]LiveCore {
    var list: std.ArrayList(LiveCore) = .empty;
    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return list.items;
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (entry.kind != .directory and entry.kind != .unknown) continue;
        const sock = try Io.Dir.path.join(arena, &.{ parent, entry.name, socket_name });
        if (!socketAccepts(io, sock)) continue;
        try list.append(arena, .{
            .id = try arena.dupe(u8, entry.name),
            .socket = sock,
        });
    }
    return list.items;
}

/// Returns the socket path for live session `id` under `parent`, or null if no
/// core is listening on it.
pub fn liveSocket(arena: Allocator, io: Io, parent: []const u8, id: []const u8) Allocator.Error!?[]const u8 {
    if (!isSafeName(id)) return null;
    const sock = try Io.Dir.path.join(arena, &.{ parent, id, socket_name });
    if (!socketAccepts(io, sock)) return null;
    return sock;
}

fn alive(pid: std.posix.pid_t) bool {
    std.posix.kill(pid, @fromBackingInt(0)) catch |err| return err == error.PermissionDenied;
    return true;
}

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

/// Copies `from` to `to`, using copy-on-write (`clonefile`) on macOS when available.
fn clone(gpa: Allocator, io: Io, from: []const u8, to: []const u8) !void {
    if (builtin.os.tag.isDarwin()) {
        const source = try gpa.dupeSentinel(u8, from, 0);
        defer gpa.free(source);
        const target = try gpa.dupeSentinel(u8, to, 0);
        defer gpa.free(target);
        if (clonefile(source, target, 0) == 0) return;
    }
    try Io.Dir.cwd().copyFile(from, Io.Dir.cwd(), to, io, .{});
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
    const socket = std.mem.print(&buffer, "{s}/{s}", .{ root, socket_name }) catch return false;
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

    const socket = try Io.Dir.path.join(arena, &.{ Io.Dir.path.dirname(bin).?, socket_name });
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

/// Queries the core socket at `socket` for `check`, returning the outcome in
/// `arena`.
fn query(arena: Allocator, io: Io, socket: []const u8, check: Check) !protocol.Response.Outcome {
    const stream = try (try unixAddress(socket)).connect(io);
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
        .limited(max_line),
    ) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => error.NoAnswer,
    };
    _ = reader.interface.takeByte() catch return error.NoAnswer;
    const line = answer.written();
    return switch (try wire.readMessage(arena, line, .{ .of = checkOf })) {
        .response => |response| response.outcome,
        else => error.NoAnswer,
    };
}

/// A shim sends one request: `sandbox_run`.
fn checkOf(_: ?*anyopaque, _: protocol.RequestId) ?std.meta.Tag(protocol.Request.Method) {
    return .sandbox_run;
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
const helpers = @import("testing.zig");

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
        yes: bool = true,
        questions: std.ArrayList([]const u8) = .empty,
        abandon: ?*Abandoned = null,

        const Self = @This();

        fn ask(ctx: *anyopaque, question: []const u8, _: []const *const Latch) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.abandon) |flag| flag.set(testing.io);
            self.questions.append(
                testing.allocator,
                testing.allocator.dupe(u8, question) catch unreachable,
            ) catch unreachable;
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
    var base_policy = try sandbox.build(arena, testing.io, base, places, &problems);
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

    var live: Abandoned = .{};
    const running = &live;
    const push: Check = .{ .command = "tool", .args = &.{ "push", "a b", "it's" }, .cwd = "/work" };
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
    var gone: Abandoned = .{};
    gone.set(testing.io);
    try testing.expectEqualStrings(
        "tool ended before the user allowed it",
        (try policies.answer(arena, .{ .command = "tool" }, &gone)).reason,
    );
    try testing.expectEqual(@as(usize, 2), fakes.questions.items.len);
    var ending: Abandoned = .{};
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
        calls: *sandbox.Calls,
        asked: usize = 0,
        /// The call that ends while the user decides.
        ends: ?u64 = null,

        const Self = @This();

        fn ask(ctx: *anyopaque, _: []const u8, ends: []const *const Latch) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.asked += 1;
            if (self.ends) |call| self.calls.end(testing.io, call);
            for (ends) |latch| if (latch.isSet()) return false;
            return true;
        }
    };
    var fakes: Fakes = .{ .calls = &calls };
    const base: []const sandbox.Spec = &.{.{}};
    const places: sandbox.Places = .{ .cwd = "/work" };
    var problems: std.ArrayList([]const u8) = .empty;
    var base_policy = try sandbox.build(arena, testing.io, base, places, &problems);
    var policies: Policies = .{
        .io = testing.io,
        .base = base,
        .commands = &.{
            .{ .name = "tool", .decision = .{ .ask = .{} } },
            .{ .name = "free", .decision = .{ .rules = .{} } },
        },
        .places = places,
        .root = "/nowhere",
        .bin = "/nowhere/bin",
        .env = &env,
        .base_policy = &base_policy,
        .asker = .{ .ctx = &fakes, .ask = Fakes.ask },
        .calls = &calls,
    };
    var live: Abandoned = .{};

    const call = try calls.start(testing.io, null);
    try testing.expectEqual(.allow, (try policies.answer(arena, .{ .command = "tool", .call = call }, &live)).verdict);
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
    var policies: Policies = .{
        .io = testing.io,
        .base = base,
        .commands = &.{.{ .name = "tool", .decision = .{ .rules = .{ .write = .{ .allow = &.{"."} } } } }},
        .places = places,
        .root = "/nowhere",
        .bin = "/nowhere/bin",
        .env = &env,
        .base_policy = &base_policy,
        .calls = &calls,
    };
    var live: Abandoned = .{};

    const call = try calls.start(testing.io, &other_limits);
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
        fn ask(_: *anyopaque, _: []const u8, _: []const *const Latch) bool {
            return false;
        }

        fn decide(
            _: *anyopaque,
            _: Allocator,
            function: u32,
            check: Check,
            _: *const Abandoned,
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

    var live: Abandoned = .{};
    try testing.expectEqualStrings(
        "nothing can decide for gate",
        (try policies.answer(arena, .{ .command = "gate" }, &live)).reason,
    );
    policies.judge = .{ .ctx = &fakes, .decide = Fakes.decide };
    try testing.expectEqualStrings(
        "only push",
        (try policies.answer(arena, .{ .command = "gate", .args = &.{"pull"} }, &live)).reason,
    );
    try testing.expectEqualStrings(
        "the user did not allow gate push",
        (try policies.answer(arena, .{ .command = "gate", .args = &.{"push"}, .cwd = "/work" }, &live)).reason,
    );
}

/// A core's socket in a test directory, with a decider that records the
/// checks and allows each with `env`.
const TestCore = struct {
    tmp: helpers.TempDir,
    socket_set: *Socket,
    socket: []const u8,
    ui: ?Ui = null,
    env: []const []const u8 = &.{},
    args: std.atomic.Value(usize) = .init(0),
    calls: std.atomic.Value(usize) = .init(0),
    /// Whether a check waits until it is abandoned.
    wait: bool = false,
    abandoned: Io.Event = .unset,

    fn init(self: *TestCore, arena: Allocator, ui: ?Ui) !void {
        self.* = .{ .tmp = try helpers.TempDir.init(), .socket_set = undefined, .socket = undefined, .ui = ui };
        errdefer self.tmp.cleanup();
        const root = try arena.dupe(u8, self.tmp.path());
        self.socket = try Io.Dir.path.join(arena, &.{ root, socket_name });
        self.socket_set = try Socket.listen(
            testing.allocator,
            testing.io,
            root,
            .{ .ctx = self, .decide = decide },
            self.ui,
        );
    }

    fn deinit(self: *TestCore) void {
        self.socket_set.destroy();
        self.tmp.cleanup();
        self.* = undefined;
    }

    fn decide(ctx: *anyopaque, _: Allocator, check: Check, abandoned: *const Abandoned) Allocator.Error!Checked {
        const self: *TestCore = @ptrCast(@alignCast(ctx));
        var total: usize = 0;
        for (check.args) |arg| total += arg.len;
        self.args.store(total, .release);
        _ = self.calls.fetchAdd(1, .acq_rel);
        if (self.wait) {
            while (!abandoned.isSet()) Io.sleep(
                testing.io,
                .fromMilliseconds(1),
                .awake,
            ) catch return .{ .verdict = .deny };
            self.abandoned.set(testing.io);
        }
        return .{ .verdict = .allow, .path = "/bin/true", .env = self.env };
    }
};

/// Sends `line` to the socket and returns the line that answers it, or null
/// when the core closes the connection without an answer.
fn sendRaw(arena: Allocator, socket: []const u8, line: []const u8) !?[]const u8 {
    const io = testing.io;
    const stream = try (try unixAddress(socket)).connect(io);
    defer stream.close(io);
    var out_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    // ziglint-ignore: Z026
    writer.interface.writeAll(line) catch {};
    // ziglint-ignore: Z026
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
    try wire.writeRequest(
        &line.writer,
        .{ .id = 1, .method = .{ .sandbox_run = .{ .command = "tool", .args = &.{arg} } } },
    );
    return line.written();
}

test "the socket of the core answers a line of up to 1 MiB and closes on a longer one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var core: TestCore = undefined;
    try core.init(arena, null);
    defer core.deinit();

    const large = (try sendRaw(arena, core.socket, try checkLine(arena, 200 * 1024))).?;
    try testing.expectEqual(
        .allow,
        (try wire.readMessage(arena, large, .{ .of = checkOf })).response.outcome.result.sandbox_run.verdict,
    );
    try testing.expectEqual(200 * 1024, core.args.load(.acquire));

    try testing.expectEqual(null, try sendRaw(arena, core.socket, try checkLine(arena, max_line)));
    try testing.expectEqual(1, core.calls.load(.acquire));
}

test "the socket gives a client that is not a shim to the UI with its first line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Echo = struct {
        /// Answers with the first line and the next one.
        fn serve(_: *anyopaque, first: []const u8, stream: net.Stream, reader: *net.Stream.Reader) Io.Cancelable!void {
            var line: [64]u8 = undefined;
            const next = reader.interface.takeDelimiterInclusive('\n') catch return;
            const text = std.mem.print(&line, "{s} {s}", .{ first, next }) catch return;
            var out_buffer: [64]u8 = undefined;
            var writer = stream.writer(testing.io, &out_buffer);
            writer.interface.writeAll(text) catch return;
            writer.interface.flush() catch return;
        }
    };
    var core: TestCore = undefined;
    try core.init(arena, .{ .ctx = undefined, .serve = Echo.serve });
    defer core.deinit();

    const detach = "{\"id\":1,\"method\":\"detach\"}";
    try testing.expectEqualStrings(
        detach ++ " {\"id\":2,\"method\":\"stop\"}",
        (try sendRaw(arena, core.socket, detach ++ "\n{\"id\":2,\"method\":\"stop\"}\n")).?,
    );
    const checked = (try sendRaw(arena, core.socket, try checkLine(arena, 1))).?;
    try testing.expectEqual(
        .allow,
        (try wire.readMessage(arena, checked, .{ .of = checkOf })).response.outcome.result.sandbox_run.verdict,
    );
}

test "a check on a socket without command rules is unsupported" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = try helpers.TempDir.init();
    defer tmp.cleanup();
    const root = tmp.path();
    const set = try Socket.listen(testing.allocator, io, root, null, null);
    defer set.destroy();

    const socket = try Io.Dir.path.join(arena, &.{ root, socket_name });
    const answer = (try sendRaw(arena, socket, try checkLine(arena, 1))).?;
    const outcome = (try wire.readMessage(arena, answer, .{ .of = checkOf })).response.outcome;
    try testing.expectEqual(.unsupported, outcome.err.code);
}

test "a live core's socket is found directly by its session id and requires a listening socket" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = try helpers.TempDir.init();
    defer tmp.cleanup();
    const parent = tmp.path();

    const live_id = "20260101T000001-00000001";
    const live_dir = try Io.Dir.path.join(arena, &.{ parent, live_id });
    try Io.Dir.cwd().createDirPath(io, live_dir);
    try writePid(io, live_dir, std.c.getpid());
    const sock = try Socket.listen(testing.allocator, io, live_dir, null, null);
    defer sock.destroy();

    // A directory whose socket is dead (even with a live PID) is not live.
    const stale_id = "20260101T000002-00000002";
    const stale_dir = try Io.Dir.path.join(arena, &.{ parent, stale_id });
    try Io.Dir.cwd().createDirPath(io, stale_dir);
    try writePid(io, stale_dir, std.c.getpid());
    const stale_sock = try Socket.listen(testing.allocator, io, stale_dir, null, null);
    stale_sock.destroy();

    try testing.expectEqualStrings(
        try Io.Dir.path.join(arena, &.{ live_dir, "sock" }),
        (try liveSocket(arena, io, parent, live_id)).?,
    );
    try testing.expectEqual(null, try liveSocket(arena, io, parent, stale_id));
    try testing.expectEqual(null, try liveSocket(arena, io, parent, "other"));
    try testing.expectEqual(null, try liveSocket(arena, io, parent, "../escape"));
    try testing.expectEqual(@as(?u32, @intCast(std.c.getpid())), readPid(io, live_dir));

    // Stale directory with a refused socket is removed, while live and live-pid log dirs stay.
    const ui_dir = try Io.Dir.path.join(arena, &.{ parent, "ui-live" });
    try Io.Dir.cwd().createDirPath(io, ui_dir);
    try writePid(io, ui_dir, std.c.getpid());
    const dead_ui_dir = try Io.Dir.path.join(arena, &.{ parent, "ui-dead" });
    try Io.Dir.cwd().createDirPath(io, dead_ui_dir);
    try writePid(io, dead_ui_dir, 2147483646);

    removeStale(testing.allocator, io, parent);
    try Io.Dir.cwd().access(io, live_dir, .{});
    try Io.Dir.cwd().access(io, ui_dir, .{});
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, stale_dir, .{}));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, dead_ui_dir, .{}));
}

test "runtimeParent uses jig under per-user dirs and jig-<uid> under /tmp" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = try helpers.TempDir.init();
    defer tmp.cleanup();

    var env: std.process.Environ.Map = .init(arena);
    if (builtin.os.tag.isDarwin()) {
        try env.put("TMPDIR", tmp.path());
        try testing.expectEqualStrings(
            try Io.Dir.path.join(arena, &.{ tmp.path(), "jig" }),
            try runtimeParent(arena, io, &env),
        );
        try env.put("TMPDIR", "/tmp");
        try testing.expectEqualStrings(
            try arena.print("/private/tmp/jig-{d}", .{std.c.getuid()}),
            try runtimeParent(arena, io, &env),
        );
    } else {
        try env.put("XDG_RUNTIME_DIR", tmp.path());
        try testing.expectEqualStrings(
            try Io.Dir.path.join(arena, &.{ tmp.path(), "jig" }),
            try runtimeParent(arena, io, &env),
        );
        try testing.expect(env.swapRemove("XDG_RUNTIME_DIR"));
        try testing.expectEqualStrings(
            try arena.print("/tmp/jig-{d}", .{std.c.getuid()}),
            try runtimeParent(arena, io, &env),
        );
    }
}

test "removeOwned removes session dirs owned by this PID and keeps ui dirs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = try helpers.TempDir.init();
    defer tmp.cleanup();
    const parent = tmp.path();

    const owned = try Io.Dir.path.join(arena, &.{ parent, "sess-owned" });
    const other = try Io.Dir.path.join(arena, &.{ parent, "sess-other" });
    const ui_dir = try Io.Dir.path.join(arena, &.{ parent, "ui-self" });
    for ([_][]const u8{ owned, other, ui_dir }) |dir| try Io.Dir.cwd().createDirPath(io, dir);
    try writePid(io, owned, std.c.getpid());
    try writePid(io, other, 2147483646);
    try writePid(io, ui_dir, std.c.getpid());

    removeOwned(testing.allocator, io, parent);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, owned, .{}));
    try Io.Dir.cwd().access(io, other, .{});
    try Io.Dir.cwd().access(io, ui_dir, .{});
}

test "Runtime.create refuses to clobber a session directory with a listening socket" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = try helpers.TempDir.init();
    defer tmp.cleanup();
    const env = try tmp.env(arena);

    const rt = try Runtime.create(testing.allocator, arena, io, &env, "sess-busy", null);
    defer removeRoot(io, rt.root);
    const sock = try Socket.listen(testing.allocator, io, rt.root, null, null);
    defer sock.destroy();

    try testing.expectError(
        error.AddressInUse,
        Runtime.create(testing.allocator, arena, io, &env, "sess-busy", null),
    );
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
    try core.init(arena, null);
    defer core.deinit();
    core.wait = true;

    for ([_]bool{ true, false }, 1..) |ends, round| {
        core.abandoned.reset();
        const stream = try (try unixAddress(core.socket)).connect(testing.io);
        defer stream.close(testing.io);
        var buffer: [4096]u8 = undefined;
        var writer = stream.writer(testing.io, &buffer);
        try writer.interface.writeAll(try checkLine(arena, 1));
        try writer.interface.flush();
        const deadline = Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(5));
        while (core.calls.load(.acquire) < round) {
            if (!Io.Clock.awake.now(testing.io).compare(.lt, deadline)) return error.Timeout;
            try Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        }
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

        const Self = @This();

        /// Waits as a dialog does, until a cancel ends the wait.
        fn decide(ctx: *anyopaque, _: Allocator, _: Check, _: *const Abandoned) Allocator.Error!Checked {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.entered.set(testing.io);
            while (true) {
                Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {
                    return .{ .verdict = .deny };
                };
            }
        }
    };
    var waiter: Waiter = .{};
    const address = try net.IpAddress.parseIp4("127.0.0.1", 0);
    const server = try address.listen(io, .{});
    const set = try Socket.serve(testing.allocator, io, server, .{ .ctx = &waiter, .decide = Waiter.decide }, null);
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
    var tmp = try helpers.TempDir.init();
    defer tmp.cleanup();
    const socket = try Io.Dir.path.join(arena, &.{ tmp.path(), socket_name });
    var server = try (try unixAddress(socket)).listen(io, .{});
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
    const asked = query(arena, io, socket, .{ .command = "tool" });
    // ziglint-ignore: Z026
    answering.cancel(io) catch {};
    try testing.expectError(error.NoAnswer, asked);
}

test "unixAddress rejects paths that exceed the platform sun_path limit" {
    const too_long: [105]u8 = @splat('a');
    if (builtin.os.tag.isDarwin()) {
        try testing.expectError(error.NameTooLong, unixAddress(&too_long));
    }
    const over_max: [net.UnixAddress.max_len]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, unixAddress(&over_max));
}
