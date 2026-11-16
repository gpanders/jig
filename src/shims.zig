//! Shims: copies of the jig program, one for each command with an entry in
//! `jig.sandbox.commands`, in a directory first on the PATH of commands. The
//! sandbox lets them start outside itself. A shim asks the core over a socket
//! that only shims can reach, and runs what the core answers: the command in
//! its own sandbox, or nothing with a reason.

const std = @import("std");
const builtin = @import("builtin");

const sandbox = @import("sandbox.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = std.Io.net;

/// The name of the socket in the directory of a core's shims.
const socket_name = "core.sock";

/// What a shim asks.
pub const Request = struct {
    /// The name of the command: the name of the shim.
    command: []const u8,
    /// The arguments after the name.
    args: []const []const u8 = &.{},
    cwd: []const u8 = "",
};

/// What the core answers.
pub const Answer = struct {
    kind: Kind,
    /// The real program.
    path: []const u8 = "",
    /// The Seatbelt profile of a command that runs in its own sandbox.
    profile: []const u8 = "",
    /// Why a command does not run.
    reason: []const u8 = "",
    /// `NAME=value`: the variables that the command gets besides the caller's.
    env: []const []const u8 = &.{},

    pub const Kind = enum { sandbox, deny };
};

/// Decides what a command gets. Called from any task, once for each run.
pub const Decider = struct {
    ctx: *anyopaque,
    decide: *const fn (ctx: *anyopaque, arena: Allocator, request: Request) Allocator.Error!Answer,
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
        var in_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &in_buffer);
        var out_buffer: [4096]u8 = undefined;
        var writer = stream.writer(self.io, &out_buffer);
        const line = reader.interface.takeDelimiterExclusive('\n') catch return;
        const request = std.json.parseFromSliceLeaky(Request, arena, line, .{ .ignore_unknown_fields = true }) catch return;
        const decided = self.decider.decide(self.decider.ctx, arena, request) catch
            Answer{ .kind = .deny, .reason = "jig ran out of memory" };
        var json: std.json.Stringify = .{ .writer = &writer.interface };
        json.write(decided) catch return;
        writer.interface.writeByte('\n') catch return;
        writer.interface.flush() catch return;
    }
};

/// The directory of the shims of this core, below `temp`, in `arena`.
pub fn rootPath(io: Io, arena: Allocator, temp: []const u8) ![]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real_temp = buffer[0..try Io.Dir.cwd().realPathFile(io, temp, &buffer)];
    return std.fmt.allocPrint(arena, "{s}/jig-{d}/{d}", .{ real_temp, std.c.getuid(), std.c.getpid() });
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

    pub fn decider(self: *Policies) Decider {
        return .{ .ctx = self, .decide = decide };
    }

    fn decide(ctx: *anyopaque, arena: Allocator, request: Request) Allocator.Error!Answer {
        const self: *Policies = @ptrCast(@alignCast(ctx));
        return self.answer(arena, request);
    }

    /// What the command of `request` gets, in `arena`.
    pub fn answer(self: *const Policies, arena: Allocator, request: Request) Allocator.Error!Answer {
        const command = for (self.commands) |entry| {
            if (std.mem.eql(u8, entry.name, request.command)) break entry;
        } else return .{ .kind = .deny, .reason = try std.fmt.allocPrint(arena, "the sandbox has no entry for {s}", .{request.command}) };
        if (command.decision == .deny) return .{ .kind = .deny, .reason = command.decision.deny };
        const path = try find(self.io, arena, self.env.get("PATH") orelse "", command.name, self.bin) orelse
            return .{ .kind = .deny, .reason = try std.fmt.allocPrint(arena, "{s}: command not found", .{command.name}) };
        switch (command.decision) {
            .deny => unreachable,
            .rules => |rules| {
                var problems: std.ArrayList([]const u8) = .empty;
                var places = self.places;
                places.sealed = try std.mem.concat(arena, []const u8, &.{ self.places.sealed, &.{self.root} });
                var policy = try sandbox.buildFor(self.io, arena, self.base, rules, places, &problems);
                policy.hidden_sockets = &.{self.root};
                var env: std.ArrayList([]const u8) = .empty;
                for (self.env.keys(), self.env.values()) |name, value| {
                    if (!policy.passes(name) or self.base_policy.passes(name)) continue;
                    try env.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ name, value }));
                }
                return .{ .kind = .sandbox, .path = path, .profile = try policy.profile(arena), .env = env.items };
            },
        }
    }
};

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
    var out_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buffer[0..try std.process.currentPath(io, &cwd_buffer)];
    var json: std.json.Stringify = .{ .writer = &writer.interface };
    try json.write(Request{ .command = name, .args = args, .cwd = cwd });
    try writer.interface.writeByte('\n');
    try writer.interface.flush();

    var in_buffer: [64 * 1024]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    const line = reader.interface.takeDelimiterExclusive('\n') catch return error.NoAnswer;
    const decided = try std.json.parseFromSliceLeaky(Answer, arena, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    switch (decided.kind) {
        .deny => {
            try err.print("jig: {s}\n", .{decided.reason});
            try err.flush();
            return 1;
        },
        .sandbox => {
            try putAll(env, decided.env);
            var detail: []const u8 = "";
            const profile = try arena.dupeSentinel(u8, decided.profile, 0);
            sandbox.enter(profile, &detail) catch |failure| {
                try err.print("jig: cannot apply the sandbox of {s}: {s}{s}{t}\n", .{ name, detail, if (detail.len == 0) "" else ": ", failure });
                try err.flush();
                return 126;
            };
            return exec(io, arena, decided.path, args, env);
        },
    }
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
