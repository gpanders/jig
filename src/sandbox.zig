//! Sandbox policy for agent file access, network access and command
//! environment filtering.

const std = @import("std");
const denials = @import("denials.zig");
const Latch = @import("Latch.zig");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Access = enum { read, write };
pub const Effect = enum { allow, deny };
pub const Network = enum { open, none };

pub const Rule = struct {
    /// An absolute path pattern with its fixed part resolved, or a literal path for a fixed rule.
    pattern: []const u8,
    effect: Effect,
    /// Fixed rules win over all user rules. Command rules win ties with base rules.
    rank: Rank = .base,

    fn prefixLength(self: Rule) usize {
        return if (self.rank == .fixed) self.pattern.len else fixedLength(self.pattern);
    }

    fn matchesPath(self: Rule, path: []const u8) bool {
        return if (self.rank == .fixed) below(self.pattern, path) else matches(self.pattern, path);
    }
};

pub const Rank = enum(u2) { base, command, fixed };

/// User-specified sandbox rules before path resolution.
pub const Spec = struct {
    read: Lists = .{},
    write: Lists = .{},
    network: ?Network = null,
    env: Env = .{},
    /// Per-command overrides replacing base rules. Valid only on the base spec.
    commands: []const Command = &.{},

    pub const Lists = struct {
        allow: []const []const u8 = &.{},
        deny: []const []const u8 = &.{},
    };

    pub const Env = struct {
        /// The names of the variables that a command gets, with `*`.
        allow: []const []const u8 = &.{},
    };
};

/// Per-command shim rule and its decision policy.
pub const Command = struct {
    name: []const u8,
    decision: Decision,
};

pub const Decision = union(enum) {
    /// The base with these rules joined in.
    rules: Spec,
    /// Denies execution and returns the reason to the caller.
    deny: []const u8,
    /// Runs with these rules joined in when the user allows it.
    ask: Spec,
    /// The config decides at each run. The number names the decision to
    /// whoever reads the config.
    function: u32,
};

/// Where the relative and the `~` patterns start.
pub const Places = struct {
    cwd: []const u8,
    home: ?[]const u8 = null,
    /// Absolute paths that commands may not read or write, such as the
    /// credential file of jig.
    closed: []const []const u8 = &.{},
    /// Absolute paths that commands may read but not write.
    sealed: []const []const u8 = &.{},
    /// Absolute paths that commands may read, regardless of the rules, but
    /// not write.
    readable: []const []const u8 = &.{},
};

pub const Policy = struct {
    /// Sorted so that the last rule that matches a path decides.
    read: []const Rule = &.{},
    write: []const Rule = &.{},
    network: Network = .open,
    /// The names of the variables that a command gets, with `*`.
    env: []const []const u8 = &.{},
    /// A directory whose programs start outside the sandbox: the shims.
    shims: ?[]const u8 = null,
    /// Resolved executable paths denied direct `process-exec` in the base profile.
    blocked_exec: []const []const u8 = &.{},
    /// Directories of sockets that no process in the sandbox may connect to.
    hidden_sockets: []const []const u8 = &.{},

    /// Whether the policy allows `access` to the resolved path `path`.
    pub fn allows(self: *const Policy, access: Access, path: []const u8) bool {
        var allowed = access == .read;
        for (if (access == .read) self.read else self.write) |rule| {
            if (rule.matchesPath(path)) {
                allowed = rule.effect == .allow;
            }
        }
        return allowed;
    }

    /// Whether a command gets the environment variable `name`.
    pub fn passes(self: *const Policy, name: []const u8) bool {
        for (self.env) |pattern| {
            if (glob(pattern, name)) return true;
        }
        return false;
    }

    /// The Seatbelt profile that applies the limits of the policy to a process.
    pub fn profile(self: *const Policy, arena: Allocator) Allocator.Error![:0]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(
            arena,
            "(version 1)\n(allow default)\n(deny file-write*" ++ logged ++ ")\n",
        );
        // Every process opens these, and a denial of them says nothing.
        try out.appendSlice(
            arena,
            "(deny file-write* (literal \"/dev/dtracehelper\") (literal \"/dev/tty\") (with no-log))\n",
        );
        for (self.write) |rule| try profileRule(arena, &out, rule, "file-write*");
        for (self.read) |rule| try profileRule(arena, &out, rule, "file-read*");
        // Renaming a directory above a write deny would move protected paths
        // outside the rule, so block writes on each ancestor directory too.
        var above: std.ArrayList([]const u8) = .empty;
        for (self.write) |rule| {
            if (rule.effect != .deny) continue;
            const fixed = rule.pattern[0..rule.prefixLength()];
            // A pattern with a wildcard closes paths inside the directory of its fixed part.
            var parent: ?[]const u8 = if (fixed.len < rule.pattern.len)
                fixed[0 .. std.mem.findScalarLast(u8, fixed, '/') orelse 0]
            else
                Io.Dir.path.dirname(fixed);
            while (parent) |dir| : (parent = Io.Dir.path.dirname(dir)) {
                if (dir.len <= 1) break;
                for (above.items) |known| {
                    if (std.mem.eql(u8, known, dir)) break;
                } else try above.append(arena, dir);
            }
        }
        for (above.items) |dir| {
            try out.appendSlice(arena, "(deny file-write-unlink (literal ");
            try quote(arena, &out, dir);
            try out.appendSlice(arena, ")" ++ logged ++ ")\n");
        }
        if (self.network == .none) {
            try out.appendSlice(arena, "(deny network*" ++ logged ++ ")\n");
        }
        for (self.hidden_sockets) |dir| {
            try out.appendSlice(arena, "(deny network-outbound (remote unix-socket (subpath ");
            try quote(arena, &out, dir);
            try out.appendSlice(arena, "))" ++ logged ++ ")\n");
        }
        for (self.blocked_exec) |path| {
            if (hasControl(path)) continue;
            try out.appendSlice(arena, "(deny process-exec (literal ");
            try quote(arena, &out, path);
            try out.appendSlice(arena, ")" ++ logged ++ ")\n");
        }
        if (self.shims) |dir| {
            try out.appendSlice(arena, "(allow process-exec (with no-sandbox) (subpath ");
            try quote(arena, &out, dir);
            try out.appendSlice(arena, "))\n");
        }
        return out.toOwnedSliceSentinel(arena, 0);
    }

    /// Formats a summary of sandbox restrictions for the model prompt.
    pub fn describe(self: *const Policy, arena: Allocator) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "A sandbox limits the tools and the commands.\n");
        try list(arena, &out, "- Writes are allowed only below: ", self.write, .allow);
        try list(arena, &out, "- Writes are not allowed below: ", self.write, .deny);
        try list(arena, &out, "- Reads are not allowed below: ", self.read, .deny);
        try list(arena, &out, "- But reads are allowed below: ", self.read, .allow);
        try out.print(arena, "- Network: {s}.\n", .{if (self.network == .open) "allowed" else "not allowed"});
        try out.appendSlice(
            arena,
            "- \"Operation not permitted\" from a command is the sandbox, and the result of the command lists what " ++
                "the sandbox denied. Do not try to go around it; tell the user what you need.\n",
        );
        return out.items;
    }

    fn list(
        arena: Allocator,
        out: *std.ArrayList(u8),
        title: []const u8,
        rules: []const Rule,
        effect: Effect,
    ) Allocator.Error!void {
        var count: usize = 0;
        for (rules) |rule| {
            // Fixed rules hold internal/per-session paths (credentials, shim runtime, session output).
            if (rule.rank == .fixed) continue;
            if (rule.effect == effect) {
                try out.appendSlice(arena, if (count == 0) title else ", ");
                try out.appendSlice(arena, rule.pattern);
                count += 1;
            }
        }
        if (count > 0) {
            try out.append(arena, '\n');
        }
    }
};

/// Active sandbox configuration passed to tools.
pub const Sandbox = struct {
    policy: Policy,
    cwd: []const u8,
    specs: []const Spec = &.{},
    places: ?Places = null,
    /// The jig program, on a system where it can put a command in a kernel sandbox.
    launcher: ?[:0]const u8 = null,
    /// What every command runs under, once `tagged`.
    profile: [:0]const u8 = "",
    /// Kernel denial watcher for attributing sandbox denials to tool calls.
    /// It tells calls apart only when `calls` numbers them.
    watch: ?*denials.Watch = null,
    /// Numbers the tool calls that run commands. Null leaves them unnumbered.
    calls: ?*Calls = null,
    hints: ?Hints = null,

    /// Whether the tools may have `access` to `path`. `path` can be relative.
    pub fn permits(self: *const Sandbox, arena: Allocator, io: Io, access: Access, path: []const u8) !bool {
        return self.policy.allows(access, try resolve(arena, io, self.cwd, path));
    }

    /// Deep-copies policy and path slices into `arena` so background jobs stay
    /// valid if the calling agent changes directory.
    pub fn dupe(self: Sandbox, arena: Allocator) Allocator.Error!Sandbox {
        return .{
            .policy = try dupePolicy(arena, self.policy),
            .cwd = try arena.dupe(u8, self.cwd),
            .specs = try dupeSpecs(arena, self.specs),
            .places = if (self.places) |p| try dupePlaces(arena, p) else null,
            .launcher = if (self.launcher) |l| try arena.dupeSentinel(u8, l, 0) else null,
            .profile = try arena.dupeSentinel(u8, self.profile, 0),
            .watch = self.watch,
            .calls = self.calls,
            .hints = self.hints,
        };
    }
};

fn dupeStrings(arena: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *slot| slot.* = try arena.dupe(u8, item);
    return out;
}

fn dupeRules(arena: Allocator, rules: []const Rule) Allocator.Error![]const Rule {
    const out = try arena.alloc(Rule, rules.len);
    for (rules, out) |rule, *slot| slot.* = .{
        .pattern = try arena.dupe(u8, rule.pattern),
        .effect = rule.effect,
        .rank = rule.rank,
    };
    return out;
}

fn dupePolicy(arena: Allocator, policy: Policy) Allocator.Error!Policy {
    return .{
        .read = try dupeRules(arena, policy.read),
        .write = try dupeRules(arena, policy.write),
        .network = policy.network,
        .env = try dupeStrings(arena, policy.env),
        .shims = if (policy.shims) |s| try arena.dupe(u8, s) else null,
        .blocked_exec = try dupeStrings(arena, policy.blocked_exec),
        .hidden_sockets = try dupeStrings(arena, policy.hidden_sockets),
    };
}

fn dupePlaces(arena: Allocator, places: Places) Allocator.Error!Places {
    return .{
        .cwd = try arena.dupe(u8, places.cwd),
        .home = if (places.home) |h| try arena.dupe(u8, h) else null,
        .closed = try dupeStrings(arena, places.closed),
        .sealed = try dupeStrings(arena, places.sealed),
        .readable = try dupeStrings(arena, places.readable),
    };
}

fn dupeSpec(arena: Allocator, spec: Spec) Allocator.Error!Spec {
    const commands = try arena.alloc(Command, spec.commands.len);
    for (spec.commands, commands) |cmd, *slot| {
        slot.* = .{
            .name = try arena.dupe(u8, cmd.name),
            .decision = switch (cmd.decision) {
                .rules => |inner| .{ .rules = try dupeSpec(arena, inner) },
                .deny => |reason| .{ .deny = try arena.dupe(u8, reason) },
                .ask => |inner| .{ .ask = try dupeSpec(arena, inner) },
                .function => |id| .{ .function = id },
            },
        };
    }
    return .{
        .read = .{
            .allow = try dupeStrings(arena, spec.read.allow),
            .deny = try dupeStrings(arena, spec.read.deny),
        },
        .write = .{
            .allow = try dupeStrings(arena, spec.write.allow),
            .deny = try dupeStrings(arena, spec.write.deny),
        },
        .network = spec.network,
        .env = .{ .allow = try dupeStrings(arena, spec.env.allow) },
        .commands = commands,
    };
}

fn dupeSpecs(arena: Allocator, specs: []const Spec) Allocator.Error![]const Spec {
    const out = try arena.alloc(Spec, specs.len);
    for (specs, out) |spec, *slot| slot.* = try dupeSpec(arena, spec);
    return out;
}

/// The tool calls whose commands run, by number. A wait that follows a
/// call ends when the call ends, or at once when the call does not run.
pub const Calls = struct {
    lock: Io.Mutex = .init,
    next: u64 = 1,
    started: [max_running]u64 = undefined,
    /// The limits of each started call's place, by index in `started`.
    limits: [max_running]?*const Sandbox = undefined,
    count: usize = 0,
    waiting: std.DoublyLinkedList = .{},

    /// How many calls can run at once.
    pub const max_running = 256;

    /// A check that ends with its call.
    pub const Wait = struct {
        call: u64,
        ended: *Latch,
        node: std.DoublyLinkedList.Node = .{},
        followed: bool = false,
    };

    /// Starts a call under `limits` and returns its number, which is never
    /// zero. `limits` must outlive the call.
    pub fn start(self: *Calls, io: Io, limits: ?*const Sandbox) error{TooManyCalls}!u64 {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (self.count == max_running) return error.TooManyCalls;
        const call = self.next;
        self.next += 1;
        self.started[self.count] = call;
        self.limits[self.count] = limits;
        self.count += 1;
        return call;
    }

    /// The limits that `call` started under. Null when it does not run or
    /// started without limits.
    pub fn limitsOf(self: *Calls, io: Io, call: u64) ?*const Sandbox {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const index = std.mem.findScalar(u64, self.started[0..self.count], call) orelse return null;
        return self.limits[index];
    }

    /// Ends `call` and the checks that wait for it.
    pub fn end(self: *Calls, io: Io, call: u64) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const started = std.mem.findScalar(u64, self.started[0..self.count], call);
        std.debug.assert(started != null);
        const index = started orelse return;
        self.count -= 1;
        self.started[index] = self.started[self.count];
        self.limits[index] = self.limits[self.count];
        var node = self.waiting.first;
        while (node) |found| : (node = found.next) {
            const wait: *Wait = @fieldParentPtr("node", found);
            if (wait.call == call) wait.ended.set(io);
        }
    }

    /// Sets `wait.ended` when its call ends, or now when the call does not
    /// run. `unfollow` stops it.
    pub fn follow(self: *Calls, io: Io, wait: *Wait) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (std.mem.findScalar(u64, self.started[0..self.count], wait.call) == null) {
            return wait.ended.set(io);
        }
        self.waiting.append(&wait.node);
        wait.followed = true;
    }

    /// How many calls run.
    pub fn running(self: *Calls, io: Io) usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.count;
    }

    /// Stops `wait` from following its call.
    pub fn unfollow(self: *Calls, io: Io, wait: *Wait) void {
        if (!wait.followed) return;
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.waiting.remove(&wait.node);
        wait.followed = false;
    }
};

/// A tool call's number in `Calls`. Zero when nothing numbers it.
pub const Call = struct {
    calls: ?*Calls = null,
    id: u64 = 0,

    /// Ends the call in `calls`, with the checks that wait for it.
    pub fn end(self: Call, io: Io) void {
        if (self.calls) |calls| calls.end(io, self.id);
    }
};

/// The variable that tells a shim the tool call that started its command.
pub const call_variable = "JIG_CALL";

/// Logs a denial with the tag of the call, which `tagged` defines.
const logged = " (with message jig-call)";

/// `profile` for the call with `tag`, which the kernel logs with each denial
/// (see `denials`). A profile runs only once it is tagged.
pub fn tagged(arena: Allocator, profile: []const u8, tag: []const u8) Allocator.Error![:0]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "(define jig-call ");
    try quote(arena, &out, tag);
    try out.appendSlice(arena, ")\n");
    try out.appendSlice(arena, profile);
    return out.toOwnedSliceSentinel(arena, 0);
}

/// Lists commands whose per-command rules allow an access the base denies.
pub const Hints = struct {
    ctx: *anyopaque,
    /// The commands whose rules allow `access` to `path`, with relative
    /// patterns from `places`.
    may: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        places: ?Places,
        access: Access,
        path: []const u8,
    ) Allocator.Error![]const []const u8,
};

/// Whether this system has a kernel sandbox that jig can use.
pub const supported = builtin.os.tag.isDarwin();

/// The program name that makes jig a launcher: `jig-sandbox PROGRAM ARGS...`
/// reads a profile from `profile_fd`, applies it and runs the program. It is
/// a program name so that the launcher is not among the flags of jig.
pub const launcher_name = "jig-sandbox";
pub const profile_fd = 3;

extern "c" fn sandbox_init(profile: [*:0]const u8, flags: u64, errorbuf: *?[*:0]u8) c_int;

/// Puts this process in the sandbox of `profile`, for good.
pub fn enter(profile: [:0]const u8, detail: *[]const u8) error{ Unsupported, Refused }!void {
    if (!supported) {
        return error.Unsupported;
    }
    var message: ?[*:0]u8 = null;
    if (sandbox_init(profile.ptr, 0, &message) != 0) {
        detail.* = if (message) |text| std.mem.trim(u8, std.mem.span(text), " \n") else "";
        return error.Refused;
    }
}

/// The environment of a command: the variables of `env` that the policy lets through.
pub fn environ(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    policy: *const Policy,
) Allocator.Error!std.process.Environ {
    var shown: std.process.Environ.Map = .init(arena);
    for (env.keys(), env.values()) |name, value| {
        if (policy.passes(name)) {
            try shown.put(name, value);
        }
    }
    return .{ .block = try shown.createPosixBlock(arena, .{}) };
}

pub const LaunchFailure = struct {
    stage: enum { sandbox, start },
    err: anyerror,
};

pub const DarwinSpawn = struct {
    exe: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    dir: std.posix.fd_t,
    stdin: std.posix.fd_t,
    stdout: std.posix.fd_t,
    stderr: std.posix.fd_t,
    profile: ?[]const u8 = null,
};

/// Spawns a process in a new session on macOS with `SETSID`, `fchdir`, stdio
/// redirection, and an optional Seatbelt profile written over `profile_fd`.
pub fn spawnDarwin(io: Io, opts: DarwinSpawn) !std.posix.pid_t {
    if (comptime !supported) return error.Unsupported;
    const c = std.c;
    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.SystemResources;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.SystemResources;
    defer _ = c.posix_spawnattr_destroy(&attr);
    if (c.posix_spawnattr_setflags(&attr, .{ .SETSID = true }) != 0 or
        c.posix_spawn_file_actions_addfchdir_np(&actions, opts.dir) != 0 or
        c.posix_spawn_file_actions_adddup2(&actions, opts.stdin, 0) != 0 or
        c.posix_spawn_file_actions_adddup2(&actions, opts.stdout, 1) != 0 or
        c.posix_spawn_file_actions_adddup2(&actions, opts.stderr, 2) != 0)
    {
        return error.SystemResources;
    }
    var prof: ?[2]Io.File = null;
    defer if (prof) |ends| for (ends) |end| if (end.handle != -1) end.close(io);
    if (opts.profile != null) {
        const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        prof = .{
            .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
            .{ .handle = fds[1], .flags = .{ .nonblocking = false } },
        };
        // Set last because `profile_fd` can collide with an earlier target fd.
        if (c.posix_spawn_file_actions_adddup2(&actions, fds[0], profile_fd) != 0) {
            return error.SystemResources;
        }
    }
    var pid: std.posix.pid_t = undefined;
    const rc = c.posix_spawn(&pid, opts.exe, &actions, &attr, opts.argv, opts.envp);
    if (rc != 0) {
        return switch (@as(std.posix.E, @fromBackingInt(@intCast(rc)))) {
            .AGAIN, .NOMEM => error.SystemResources,
            .NOENT => error.FileNotFound,
            .ACCES => error.AccessDenied,
            else => |err| std.posix.unexpectedErrno(err),
        };
    }
    if (prof) |*ends| {
        ends[0].close(io);
        ends[0].handle = -1;
        // ziglint-ignore: Z026
        ends[1].writeStreamingAll(io, opts.profile.?) catch {};
    }
    return pid;
}

/// Spawns `args` under the Seatbelt `profile` via `launcher` in a new session
/// with separate stdin, stdout, and stderr pipes.
pub fn spawnPiped(
    arena: Allocator,
    io: Io,
    launcher: [:0]const u8,
    profile: [:0]const u8,
    args: []const []const u8,
    cwd: []const u8,
    envp: [*:null]const ?[*:0]const u8,
) !std.process.Child {
    if (comptime !supported) return error.Unsupported;
    const argv = try arena.allocSentinel(?[*:0]const u8, args.len + 1, null);
    argv[0] = launcher_name;
    for (args, 1..) |arg, idx| argv[idx] = try arena.dupeSentinel(u8, arg, 0);

    var dir = try Io.Dir.cwd().openDir(io, if (cwd.len > 0) cwd else ".", .{});
    defer dir.close(io);

    const stdin_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const stdin_r: Io.File = .{ .handle = stdin_fds[0], .flags = .{ .nonblocking = false } };
    const stdin_w: Io.File = .{ .handle = stdin_fds[1], .flags = .{ .nonblocking = false } };
    defer stdin_r.close(io);
    errdefer stdin_w.close(io);

    const stdout_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const stdout_r: Io.File = .{ .handle = stdout_fds[0], .flags = .{ .nonblocking = false } };
    const stdout_w: Io.File = .{ .handle = stdout_fds[1], .flags = .{ .nonblocking = false } };
    errdefer stdout_r.close(io);
    defer stdout_w.close(io);

    const stderr_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const stderr_r: Io.File = .{ .handle = stderr_fds[0], .flags = .{ .nonblocking = false } };
    const stderr_w: Io.File = .{ .handle = stderr_fds[1], .flags = .{ .nonblocking = false } };
    errdefer stderr_r.close(io);
    defer stderr_w.close(io);

    const pid = try spawnDarwin(io, .{
        .exe = launcher,
        .argv = argv.ptr,
        .envp = envp,
        .dir = dir.handle,
        .stdin = stdin_r.handle,
        .stdout = stdout_w.handle,
        .stderr = stderr_w.handle,
        .profile = profile,
    });
    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = stdin_w,
        .stdout = stdout_r,
        .stderr = stderr_r,
        .request_resource_usage_statistics = false,
    };
}

/// Runs `args` in the sandbox of the profile on `profile_fd`, in the place
/// of this process. Returns only when it fails, with the reason in `detail`.
pub fn launch(arena: Allocator, io: Io, args: []const []const u8, detail: *[]const u8) LaunchFailure {
    const profile = readProfile(arena, io) catch |err| return .{ .stage = .sandbox, .err = err };
    if (args.len == 0) {
        return .{ .stage = .sandbox, .err = error.MissingProgram };
    }
    enter(profile, detail) catch |err| return .{ .stage = .sandbox, .err = err };
    return .{ .stage = .start, .err = std.process.replace(io, .{ .argv = args }) };
}

fn readProfile(arena: Allocator, io: Io) ![:0]const u8 {
    const file: Io.File = .{ .handle = profile_fd, .flags = .{ .nonblocking = false } };
    // The program must not inherit the profile's descriptor.
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const text = try reader.interface.allocRemaining(arena, .limited(16 * 1024 * 1024));
    if (text.len == 0) {
        return error.MissingProfile;
    }
    return arena.dupeSentinel(u8, text, 0);
}

/// Baseline sandbox policy applied before user specs: minimal shell/runtime
/// paths and standard locale variables. User rules can still deny these paths.
pub const essential: Spec = .{
    .write = .{ .allow = &.{"/dev/null"} },
    .env = .{ .allow = &.{
        "PATH",     "HOME",        "TMPDIR",      "LANG",       "LC_ALL",  "LC_COLLATE",
        "LC_CTYPE", "LC_MESSAGES", "LC_MONETARY", "LC_NUMERIC", "LC_TIME",
    } },
};

/// Makes the policy from `essential` and then `specs`, in order. A pattern
/// that jig cannot use adds a line to `problems` and is left out.
pub fn build(
    arena: Allocator,
    io: Io,
    specs: []const Spec,
    places: Places,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!Policy {
    return buildFor(arena, io, specs, null, places, problems);
}

/// Like `build`, with the rules of one command after the base `specs`. Of
/// two rules with fixed parts of the same length, the command's wins.
pub fn buildFor(
    arena: Allocator,
    io: Io,
    specs: []const Spec,
    command: ?Spec,
    places: Places,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!Policy {
    var read: std.ArrayList(Rule) = .empty;
    var write: std.ArrayList(Rule) = .empty;
    var env: std.ArrayList([]const u8) = .empty;
    var network: Network = .open;
    const closed: Spec = .{ .read = .{ .deny = places.closed }, .write = .{ .deny = places.closed } };
    const sealed: Spec = .{ .write = .{ .deny = places.sealed } };
    const readable: Spec = .{ .read = .{ .allow = places.readable }, .write = .{ .deny = places.readable } };
    const own: []const Spec = if (command) |spec| &.{spec} else &.{};
    const layers = [_]struct { []const Spec, Rank }{
        .{ &.{essential}, .base },
        .{ specs, .base },
        .{ own, .command },
        .{ &.{ closed, sealed, readable }, .fixed },
    };
    for (layers) |layer| for (layer[0]) |spec| {
        const rank = layer[1];
        try addRules(arena, io, &read, spec.read.allow, .allow, rank, places, problems);
        try addRules(arena, io, &read, spec.read.deny, .deny, rank, places, problems);
        try addRules(arena, io, &write, spec.write.allow, .allow, rank, places, problems);
        try addRules(arena, io, &write, spec.write.deny, .deny, rank, places, problems);
        try env.appendSlice(arena, spec.env.allow);
        network = spec.network orelse network;
    };
    std.sort.insertion(Rule, read.items, {}, weaker);
    std.sort.insertion(Rule, write.items, {}, weaker);
    return .{ .read = read.items, .write = write.items, .network = network, .env = env.items };
}

fn addRules(
    arena: Allocator,
    io: Io,
    rules: *std.ArrayList(Rule),
    patterns: []const []const u8,
    effect: Effect,
    rank: Rank,
    places: Places,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    for (patterns) |given| {
        const resolved = if (rank == .fixed) resolve(
            arena,
            io,
            places.cwd,
            given,
        ) else absolute(arena, io, given, places);
        const pattern = resolved catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const why = switch (err) {
                    error.Empty => "it is empty",
                    error.BadCharacter => "it has a quote or a control character",
                    error.NoHome => "HOME is not set",
                    else => @errorName(err),
                };
                try problems.append(
                    arena,
                    try arena.print("the sandbox pattern {s} is not used: {s}", .{ given, why }),
                );
                continue;
            },
        };
        try rules.append(arena, .{ .pattern = pattern, .effect = effect, .rank = rank });
    }
}

const wildcards = "*?";

fn fixedLength(pattern: []const u8) usize {
    return std.mem.findAny(u8, pattern, wildcards) orelse pattern.len;
}

/// Sort order of the rules: the rule that decides comes later.
fn weaker(_: void, a: Rule, b: Rule) bool {
    if ((a.rank == .fixed) != (b.rank == .fixed)) return b.rank == .fixed;
    const a_fixed = a.prefixLength();
    const b_fixed = b.prefixLength();
    if (a_fixed != b_fixed) {
        return a_fixed < b_fixed;
    }
    if (a.rank != b.rank) {
        return @backingInt(a.rank) < @backingInt(b.rank);
    }
    return a.effect == .allow and b.effect == .deny;
}

/// The pattern as an absolute path, with the directories before its first
/// wildcard resolved.
fn absolute(arena: Allocator, io: Io, given: []const u8, places: Places) ![]const u8 {
    if (given.len == 0) {
        return error.Empty;
    }
    for (given) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '"') {
            return error.BadCharacter;
        }
    }
    var text = given;
    if (text[0] == '~' and (text.len == 1 or text[1] == '/')) {
        text = try Io.Dir.path.join(arena, &.{ places.home orelse return error.NoHome, text[1..] });
    } else if (!Io.Dir.path.isAbsolute(text)) {
        text = try Io.Dir.path.join(arena, &.{ places.cwd, text });
    }
    const fixed = fixedLength(text);
    if (fixed == text.len) {
        return resolve(arena, io, places.cwd, text);
    }
    const cut = std.mem.findScalarLast(u8, text[0..fixed], '/').?;
    const head = try resolve(arena, io, places.cwd, if (cut == 0) "/" else text[0..cut]);
    return arena.print("{s}{s}", .{ if (head.len == 1) "" else head, text[cut..] });
}

/// Whether `path` is `dir` or is below it.
fn below(dir: []const u8, path: []const u8) bool {
    if (dir.len <= 1) {
        return true;
    }
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// Whether `pattern` matches `path` or a directory above it.
pub fn matches(pattern: []const u8, path: []const u8) bool {
    if (fixedLength(pattern) == pattern.len) {
        return below(pattern, path);
    }
    if (glob(pattern, path)) {
        return true;
    }
    var end = path.len;
    while (std.mem.findScalarLast(u8, path[0..end], '/')) |slash| : (end = slash) {
        if (slash == 0) {
            break;
        }
        if (glob(pattern, path[0..slash])) {
            return true;
        }
    }
    return false;
}

/// Matches `pattern` against `text`. `*` and `?` match within one path
/// segment; `**` matches across segments (`/**/` also matches `/`).
pub fn glob(pattern: []const u8, text: []const u8) bool {
    const Wildcard = struct { p: usize, t: usize, slash: bool = false };
    var pi: usize = 0;
    var ti: usize = 0;
    var double: ?Wildcard = null;
    var single: ?Wildcard = null;

    while (pi < pattern.len or ti < text.len) {
        if (pi < pattern.len) {
            if (std.mem.startsWith(u8, pattern[pi..], "/**/")) {
                if (ti < text.len and text[ti] == '/') {
                    pi += 4;
                    ti += 1;
                    double = .{ .p = pi, .t = ti, .slash = true };
                    single = null;
                    continue;
                }
            } else if (std.mem.startsWith(u8, pattern[pi..], "**")) {
                pi += 2;
                double = .{ .p = pi, .t = ti, .slash = false };
                single = null;
                continue;
            } else if (pattern[pi] == '*') {
                pi += 1;
                single = .{ .p = pi, .t = ti };
                continue;
            } else if (ti < text.len and (if (pattern[pi] == '?') text[ti] != '/' else pattern[pi] == text[ti])) {
                pi += 1;
                ti += 1;
                continue;
            }
        }
        if (single) |*s| {
            if (s.t < text.len and text[s.t] != '/') {
                s.t += 1;
                pi = s.p;
                ti = s.t;
                continue;
            }
            single = null;
        }
        if (double) |*d| {
            if (d.slash) {
                if (std.mem.findScalarPos(u8, text, d.t, '/')) |slash| {
                    d.t = slash + 1;
                    pi = d.p;
                    ti = d.t;
                    continue;
                }
            } else if (d.t < text.len) {
                d.t += 1;
                pi = d.p;
                ti = d.t;
                continue;
            }
        }
        return false;
    }
    return true;
}

fn profileRule(arena: Allocator, out: *std.ArrayList(u8), rule: Rule, operation: []const u8) Allocator.Error!void {
    try out.print(arena, "({s} {s} ", .{ @tagName(rule.effect), operation });
    const pattern = rule.pattern;
    if (rule.prefixLength() == pattern.len) {
        try out.appendSlice(arena, "(subpath ");
        try quote(arena, out, pattern);
        try out.appendSlice(arena, ")");
        return endRule(arena, out, rule.effect);
    }
    try out.appendSlice(arena, "(regex #\"^");
    var index: usize = 0;
    while (index < pattern.len) {
        const rest = pattern[index..];
        if (std.mem.startsWith(u8, rest, "/**/")) {
            try out.appendSlice(arena, "/(.*/)?");
            index += 4;
        } else if (std.mem.startsWith(u8, rest, "**")) {
            try out.appendSlice(arena, ".*");
            index += 2;
        } else {
            switch (rest[0]) {
                '*' => try out.appendSlice(arena, "[^/]*"),
                '?' => try out.appendSlice(arena, "[^/]"),
                '.', '[', ']', '(', ')', '+', '^', '$', '|', '{', '}', '\\' => |byte| try out.appendSlice(
                    arena,
                    &.{ '\\', byte },
                ),
                else => |byte| try out.append(arena, byte),
            }
            index += 1;
        }
    }
    try out.appendSlice(arena, "(/.*)?$\")");
    return endRule(arena, out, rule.effect);
}

fn endRule(arena: Allocator, out: *std.ArrayList(u8), effect: Effect) Allocator.Error!void {
    try out.appendSlice(arena, if (effect == .deny) logged ++ ")\n" else ")\n");
}

fn hasControl(text: []const u8) bool {
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return true;
    }
    return false;
}

fn quote(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    try out.append(arena, '"');
    for (text) |byte| {
        if (byte == '"' or byte == '\\') {
            try out.append(arena, '\\');
        }
        try out.append(arena, byte);
    }
    try out.append(arena, '"');
}

/// Resolves all symlinks in `path`. Missing trailing components or dangling
/// links resolve to their target path.
pub fn resolve(arena: Allocator, io: Io, cwd: []const u8, path: []const u8) ![]const u8 {
    const full = if (Io.Dir.path.isAbsolute(path)) path else try Io.Dir.path.join(arena, &.{ cwd, path });
    return walk(arena, io, full, 0);
}

fn walk(arena: Allocator, io: Io, full: []const u8, depth: usize) ![]const u8 {
    if (depth > 32) {
        return error.SymLinkLoop;
    }
    if (Io.Dir.realPathFileAbsoluteAlloc(io, full, arena)) |real| {
        return real;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    var current: []const u8 = "/";
    var parts = std.mem.tokenizeScalar(u8, full, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) {
            continue;
        }
        if (std.mem.eql(u8, part, "..")) {
            current = Io.Dir.path.dirname(current) orelse "/";
            continue;
        }
        const next = try Io.Dir.path.join(arena, &.{ current, part });
        if (Io.Dir.realPathFileAbsoluteAlloc(io, next, arena)) |real| {
            current = real;
            continue;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        if (Io.Dir.readLinkAbsolute(io, next, &buffer)) |length| {
            const target = buffer[0..length];
            const from = if (Io.Dir.path.isAbsolute(
                target,
            )) try arena.dupe(u8, target) else try Io.Dir.path.join(arena, &.{ current, target });
            current = try walk(arena, io, from, depth + 1);
        } else |_| {
            current = next;
        }
    }
    return current;
}

const testing = std.testing;

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8 = "",
    problems: std.ArrayList([]const u8) = .empty,

    fn init(self: *Fixture) !void {
        self.* = .{ .arena_state = .init(testing.allocator), .tmp = testing.tmpDir(.{}) };
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(testing.io, &buffer);
        self.root = try self.arena().dupe(u8, buffer[0..length]);
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
        self.* = undefined;
    }

    fn arena(self: *Fixture) Allocator {
        return self.arena_state.allocator();
    }

    fn path(self: *Fixture, sub: []const u8) ![]const u8 {
        return Io.Dir.path.join(self.arena(), &.{ self.root, sub });
    }

    fn policy(self: *Fixture, specs: []const Spec) !Policy {
        return build(
            self.arena(),
            testing.io,
            specs,
            .{ .cwd = self.root, .home = try self.path("home") },
            &self.problems,
        );
    }
};

test "a glob keeps * and ? inside one path part and lets ** cross parts" {
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "/a/*.txt", "/a/b.txt", true },
        .{ "/a/*.txt", "/a/b/c.txt", false },
        .{ "/a/**.txt", "/a/b/c.txt", true },
        .{ "/a/?.txt", "/a/b.txt", true },
        .{ "/a/?.txt", "/a//.txt", false },
        .{ "/a/**/.env", "/a/.env", true },
        .{ "/a/**/.env", "/a/b/c/.env", true },
        .{ "/a/**/.env", "/a/b/c.env", false },
        .{ "/a/*", "/a/", true },
        .{ "AWS_*", "AWS_SECRET", true },
        .{ "AWS_*", "MY_AWS_SECRET", false },
        .{ "", "", true },
        .{ "a", "", false },
        .{ "/**/", "/", true },
        .{ "/**/", "/a/b/", true },
        .{ "/**/", "a", false },
        .{ "/**/**/", "/", false },
        .{ "/**/**/", "/a/", true },
        .{ "a**b*c", "a/x/b/b1c", true },
        .{ "a**b*c", "a/x/b/b1/c", false },
        .{ "a*b**c", "abx/y/bc", true },
        .{ "********x", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", false },
        .{ "/**/**/**/**/**/x", "/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a", false },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} against {s}\n", .{ case[0], case[1] });
        try testing.expectEqual(case[2], glob(case[0], case[1]));
    }
}

test "path pattern matches target and descendants without sibling prefix matches" {
    try testing.expect(matches("/a/b", "/a/b"));
    try testing.expect(matches("/a/b", "/a/b/c/d"));
    try testing.expect(!matches("/a/b", "/a/bc"));
    try testing.expect(matches("/", "/anything"));
    try testing.expect(matches("/a/*/keys", "/a/x/keys/id"));
    try testing.expect(!matches("/a/*/keys", "/a/x/y/keys"));
}

test "with no rule a read is allowed and a write is not" {
    const policy: Policy = .{};
    try testing.expect(policy.allows(.read, "/etc/hosts"));
    try testing.expect(!policy.allows(.write, "/etc/hosts"));
}

test "longer fixed prefix wins and deny wins ties over allow" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const root = fixture.root;

    // The order in the config must not matter.
    const forward = [_]Spec{.{ .write = .{
        .allow = &.{ ".", "keep/hole", "same" },
        .deny = &.{ "keep", "same", "**/.env" },
    } }};
    const backward = [_]Spec{
        .{ .write = .{ .deny = &.{ "**/.env", "same", "keep" } } },
        .{ .write = .{ .allow = &.{ "same", "keep/hole", "." } } },
    };
    for ([_][]const Spec{ &forward, &backward }) |specs| {
        const policy = try fixture.policy(specs);
        const cases = [_]struct { []const u8, bool }{
            .{ "a.txt", true },
            .{ "keep/a.txt", false },
            .{ "keep/hole/a.txt", true },
            .{ "same/a.txt", false },
            .{ "src/.env", false },
            .{ ".env", false },
        };
        for (cases) |case| {
            errdefer std.debug.print("{s}\n", .{case[0]});
            try testing.expectEqual(
                case[1],
                policy.allows(.write, try Io.Dir.path.join(fixture.arena(), &.{ root, case[0] })),
            );
        }
        try testing.expect(!policy.allows(.write, "/etc/hosts"));
    }
    try testing.expectEqual(0, fixture.problems.items.len);
}

test "command rules beat base on ties, narrower denies hold and jig rules override both" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const home = try fixture.path("home");
    const base: Spec = .{ .write = .{ .allow = &.{"."}, .deny = &.{ "~/**/.jj", "~/.ssh" } } };
    const sealed = try fixture.path("runtime/jig");
    const shim = try Io.Dir.path.join(fixture.arena(), &.{ sealed, "bin/jj" });
    const jj: Spec = .{ .write = .{ .allow = &.{ "~/**/.jj", "~", shim } } };
    const policy = try buildFor(
        fixture.arena(),
        testing.io,
        &.{base},
        jj,
        .{ .cwd = fixture.root, .home = home, .sealed = &.{sealed} },
        &fixture.problems,
    );

    try testing.expect(policy.allows(.write, try Io.Dir.path.join(fixture.arena(), &.{ home, "repo/.jj/store" })));
    try testing.expect(!policy.allows(.write, try Io.Dir.path.join(fixture.arena(), &.{ home, ".ssh/id" })));
    try testing.expect(policy.allows(.write, try Io.Dir.path.join(fixture.arena(), &.{ home, "notes" })));
    try testing.expect(!policy.allows(.write, shim));
    try testing.expect(policy.allows(.read, shim));

    // Without the command the base holds.
    const plain = try build(
        fixture.arena(),
        testing.io,
        &.{base},
        .{ .cwd = fixture.root, .home = home },
        &fixture.problems,
    );
    try testing.expect(!plain.allows(.write, try Io.Dir.path.join(fixture.arena(), &.{ home, "repo/.jj/store" })));
}

test "the profile lets the shims start outside the sandbox and keeps the sandbox from the hidden sockets" {
    const policy: Policy = .{
        .shims = "/run/jig/1/bin",
        .blocked_exec = &.{ "/usr/bin/curl", "/bad\npath" },
        .hidden_sockets = &.{"/run/jig/1"},
    };
    const profile = try policy.profile(testing.allocator);
    defer testing.allocator.free(profile);
    const deny_exec = std.mem.find(
        u8,
        profile,
        "(deny process-exec (literal \"/usr/bin/curl\") (with message jig-call))",
    ) orelse return error.TestUnexpectedResult;
    const allow_shims = std.mem.find(
        u8,
        profile,
        "(allow process-exec (with no-sandbox) (subpath \"/run/jig/1/bin\"))",
    ) orelse return error.TestUnexpectedResult;
    try testing.expect(deny_exec < allow_shims);
    try testing.expect(std.mem.find(u8, profile, "/bad") == null);
    try testing.expect(
        std.mem.find(
            u8,
            profile,
            "(deny network-outbound (remote unix-socket (subpath \"/run/jig/1\")) (with message jig-call))",
        ) != null,
    );
    const plain: Policy = .{};
    const without = try plain.profile(testing.allocator);
    defer testing.allocator.free(without);
    try testing.expect(std.mem.find(u8, without, "no-sandbox") == null);
    try testing.expect(std.mem.find(u8, without, "process-exec") == null);
}

test "a read rule denies a path and a narrower rule opens a part of it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const policy = try fixture.policy(&.{.{ .read = .{ .deny = &.{"~/.ssh"}, .allow = &.{"~/.ssh/known_hosts"} } }});
    try testing.expect(!policy.allows(.read, try fixture.path("home/.ssh/id_ed25519")));
    try testing.expect(policy.allows(.read, try fixture.path("home/.ssh/known_hosts")));
    try testing.expect(policy.allows(.read, try fixture.path("home/notes")));
}

test "a pattern through a symbolic link names the real place" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "real/inner");
    try fixture.tmp.dir.symLink(testing.io, "real", "link", .{ .is_directory = true });

    const policy = try fixture.policy(&.{.{ .write = .{ .allow = &.{ "link/inner", "link/*.txt" } } }});
    try testing.expect(policy.allows(.write, try fixture.path("real/inner/a")));
    try testing.expect(policy.allows(.write, try fixture.path("real/a.txt")));
    try testing.expect(!policy.allows(.write, try fixture.path("real/a.md")));
}

test "a pattern that cannot be used is reported and left out" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const policy = try build(
        fixture.arena(),
        testing.io,
        &.{.{ .write = .{ .allow = &.{ "", "a\"b", "~/x", "ok" } } }},
        .{ .cwd = fixture.root },
        &fixture.problems,
    );
    // The rule of `essential`, and "ok".
    try testing.expectEqual(2, policy.write.len);
    try testing.expectEqual(3, fixture.problems.items.len);
    try testing.expectEqualStrings("the sandbox pattern  is not used: it is empty", fixture.problems.items[0]);
    try testing.expectEqualStrings(
        "the sandbox pattern a\"b is not used: it has a quote or a control character",
        fixture.problems.items[1],
    );
    try testing.expectEqualStrings("the sandbox pattern ~/x is not used: HOME is not set", fixture.problems.items[2]);
}

test "the last network setting wins and the default is open" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try testing.expectEqual(.open, (try fixture.policy(&.{.{}})).network);
    try testing.expectEqual(.none, (try fixture.policy(&.{ .{ .network = .none }, .{} })).network);
    try testing.expectEqual(.open, (try fixture.policy(&.{ .{ .network = .none }, .{ .network = .open } })).network);
}

test "sandbox passes only allow-listed env vars with additive calls" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const policy = try fixture.policy(
        &.{ .{ .env = .{ .allow = &.{ "PATH", "XDG_*" } } }, .{ .env = .{ .allow = &.{"HOME"} } } },
    );
    try testing.expect(policy.passes("PATH"));
    try testing.expect(policy.passes("XDG_CONFIG_HOME"));
    try testing.expect(policy.passes("HOME"));
    try testing.expect(!policy.passes("SECRET_TOKEN"));
    try testing.expect(!policy.passes("MY_PATH"));

    const empty = try fixture.policy(&.{.{}});
    try testing.expect(!empty.passes("EDITOR"));
}

test "a sandbox always lets the variables and the writes through that commands cannot work without" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const policy = try fixture.policy(&.{.{}});
    for ([_][]const u8{
        "PATH",
        "HOME",
        "TMPDIR",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "LC_TIME",
    }) |name| try testing.expect(policy.passes(name));
    // Only the real locale settings.
    try testing.expect(!policy.passes("LC_SECRET"));
    try testing.expect(policy.allows(.write, "/dev/null"));
    try testing.expect(!policy.allows(.write, "/dev/tty"));

    // A rule of the user can still close it.
    const closed = try fixture.policy(&.{.{ .write = .{ .deny = &.{"/dev/null"} } }});
    try testing.expect(!closed.allows(.write, "/dev/null"));
}

test "a closed place of jig stays closed to reads and writes, whatever the rules of the user open" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const secret = try fixture.path("state/jig/auth.json");
    const specs = [_]Spec{.{
        .read = .{ .allow = &.{ "/", secret } },
        .write = .{ .allow = &.{ fixture.root, secret } },
    }};
    const policy = try build(
        fixture.arena(),
        testing.io,
        &specs,
        .{ .cwd = fixture.root, .closed = &.{secret} },
        &fixture.problems,
    );
    try testing.expect(!policy.allows(.read, secret));
    try testing.expect(!policy.allows(.write, secret));
    try testing.expect(policy.allows(.read, try fixture.path("state/jig/other")));
    try testing.expect(policy.allows(.write, try fixture.path("state/jig/other")));
}

test "a readable place of jig stays open to reads and closed to writes, whatever the rules of the user say" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const output = try fixture.path("state/jig/s/output");
    const specs = [_]Spec{.{
        .read = .{ .deny = &.{try fixture.path("state")} },
        .write = .{ .allow = &.{output} },
    }};
    const policy = try build(
        fixture.arena(),
        testing.io,
        &specs,
        .{ .cwd = fixture.root, .readable = &.{output} },
        &fixture.problems,
    );
    const file = try fixture.path("state/jig/s/output/call.txt");
    try testing.expect(policy.allows(.read, file));
    try testing.expect(!policy.allows(.write, file));
    try testing.expect(!policy.allows(.read, try fixture.path("state/jig/other")));
}

test "resolve follows links, also for a path that ends in nothing or in a link to nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    try fixture.tmp.dir.createDirPath(io, "real/inner");
    try fixture.tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });
    try fixture.tmp.dir.symLink(io, "real/missing.txt", "dangling", .{});
    try fixture.tmp.dir.symLink(io, "real/gone", "dangling-dir", .{ .is_directory = true });
    try fixture.tmp.dir.symLink(io, "loop-b", "loop-a", .{});
    try fixture.tmp.dir.symLink(io, "loop-a", "loop-b", .{});
    const arena = fixture.arena();

    const cases = [_][2][]const u8{
        .{ "link/inner", "real/inner" },
        .{ "link/new/file.txt", "real/new/file.txt" },
        .{ "dangling", "real/missing.txt" },
        .{ "dangling-dir/x.txt", "real/gone/x.txt" },
        .{ "link/inner/../../other", "other" },
        .{ "new/../link/x", "real/x" },
        .{ "./real/./inner", "real/inner" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(try fixture.path(case[1]), try resolve(arena, io, fixture.root, case[0]));
    }
    try testing.expectEqualStrings(
        try fixture.path("real/inner"),
        try resolve(arena, io, "/nowhere", try fixture.path("link/inner")),
    );
    try testing.expect(std.meta.isError(resolve(arena, io, fixture.root, "loop-a/x")));
}

test "Seatbelt profile emits ordered rules, blocks ancestor renames and sets network" {
    const policy: Policy = .{
        .write = &.{
            .{ .pattern = "/work", .effect = .allow },
            .{ .pattern = "/work/**/.env", .effect = .deny },
            .{ .pattern = "/home/me/.config/jig", .effect = .deny },
        },
        .read = &.{.{ .pattern = "/home/me/a \\b", .effect = .deny }},
        .network = .none,
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        \\(define jig-call "jig-1-2")
        \\(version 1)
        \\(allow default)
        \\(deny file-write* (with message jig-call))
        \\(deny file-write* (literal "/dev/dtracehelper") (literal "/dev/tty") (with no-log))
        \\(allow file-write* (subpath "/work"))
        \\(deny file-write* (regex #"^/work/(.*/)?\.env(/.*)?$") (with message jig-call))
        \\(deny file-write* (subpath "/home/me/.config/jig") (with message jig-call))
        \\(deny file-read* (subpath "/home/me/a \\b") (with message jig-call))
        \\(deny file-write-unlink (literal "/work") (with message jig-call))
        \\(deny file-write-unlink (literal "/home/me/.config") (with message jig-call))
        \\(deny file-write-unlink (literal "/home/me") (with message jig-call))
        \\(deny file-write-unlink (literal "/home") (with message jig-call))
        \\(deny network* (with message jig-call))
        \\
    , try tagged(arena_state.allocator(), try policy.profile(arena_state.allocator()), "jig-1-2"));
}

test "sandbox summary describes writable paths, closed paths and network policy" {
    const policy: Policy = .{
        .write = &.{
            .{ .pattern = "/work", .effect = .allow },
            .{ .pattern = "/work/keep", .effect = .deny },
            .{ .pattern = "/state/session-1/output", .effect = .deny, .rank = .fixed },
        },
        .read = &.{
            .{ .pattern = "/home/me/.ssh", .effect = .deny },
            .{ .pattern = "/state/session-1/output", .effect = .allow, .rank = .fixed },
        },
        .network = .none,
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const text = try policy.describe(arena_state.allocator());
    for ([_][]const u8{
        "- Writes are allowed only below: /work\n",
        "- Writes are not allowed below: /work/keep\n",
        "- Reads are not allowed below: /home/me/.ssh\n",
        "- Network: not allowed.\n",
        "Operation not permitted",
        "lists what the sandbox denied",
    }) |part| {
        errdefer std.debug.print("{s}", .{text});
        try testing.expect(std.mem.find(u8, text, part) != null);
    }
    try testing.expect(std.mem.find(u8, text, "But reads") == null);
    try testing.expect(std.mem.find(u8, text, "session-1") == null);
}

test "the environment of a command has only the allowed variables" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .init(arena_state.allocator());
    try env.put("PATH", "/bin");
    try env.put("API_TOKEN", "secret");
    try env.put("API_URL", "http://x");
    const policy: Policy = .{ .env = &.{ "PATH", "API_URL" } };
    const made = try environ(arena_state.allocator(), &env, &policy);
    try testing.expectEqualStrings("/bin", made.getPosix("PATH").?);
    try testing.expectEqualStrings("http://x", made.getPosix("API_URL").?);
    try testing.expectEqual(null, made.getPosix("API_TOKEN"));
}
