//! What the agent may touch: the files it reads and writes, the network and
//! the environment variables of its commands.

const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Access = enum { read, write };
pub const Effect = enum { allow, deny };
pub const Network = enum { open, none };

pub const Rule = struct {
    /// An absolute path pattern with its fixed part resolved.
    pattern: []const u8,
    effect: Effect,
};

/// What the user asks for, before the paths are made absolute.
pub const Spec = struct {
    read: Lists = .{},
    write: Lists = .{},
    network: ?Network = null,
    env: Env = .{},
    /// The places of jig that stay closed to writes. Null keeps what an
    /// earlier spec set, and all of them when none set it.
    protect: ?[]const Protected = null,

    pub const Lists = struct {
        allow: []const []const u8 = &.{},
        deny: []const []const u8 = &.{},
    };

    pub const Env = struct {
        hide: []const []const u8 = &.{},
        show: []const []const u8 = &.{},
    };
};

/// A place where jig keeps what runs as the user's code or records what happened.
pub const Protected = enum { config, sessions, program };

/// The places of jig, where they exist.
pub const Jig = struct {
    /// The config directory, with `init.lua`.
    config: ?[]const u8 = null,
    /// The directory of the session files.
    sessions: ?[]const u8 = null,
    /// The jig program.
    program: ?[]const u8 = null,
};

/// Where the relative and the `~` patterns start.
pub const Places = struct {
    cwd: []const u8,
    home: ?[]const u8 = null,
};

pub const Policy = struct {
    /// Sorted so that the last rule that matches a path decides.
    read: []const Rule = &.{},
    write: []const Rule = &.{},
    /// Resolved paths that no rule makes writable.
    fixed: []const []const u8 = &.{},
    network: Network = .open,
    hide: []const []const u8 = &.{},
    show: []const []const u8 = &.{},

    /// Whether the policy allows `access` to the resolved path `path`.
    pub fn allows(self: *const Policy, access: Access, path: []const u8) bool {
        if (access == .write) {
            for (self.fixed) |fixed| {
                if (below(fixed, path)) {
                    return false;
                }
            }
        }
        var allowed = access == .read;
        for (if (access == .read) self.read else self.write) |rule| {
            if (matches(rule.pattern, path)) {
                allowed = rule.effect == .allow;
            }
        }
        return allowed;
    }

    /// Whether a command does not get the environment variable `name`.
    pub fn hides(self: *const Policy, name: []const u8) bool {
        for (self.show) |pattern| {
            if (glob(pattern, name)) {
                return false;
            }
        }
        for (self.hide) |pattern| {
            if (glob(pattern, name)) {
                return true;
            }
        }
        return false;
    }

    /// The Seatbelt profile that gives a process the limits of the policy.
    pub fn profile(self: *const Policy, arena: Allocator) Allocator.Error![:0]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "(version 1)\n(allow default)\n(deny file-write*)\n");
        for (self.write) |rule| try profileRule(arena, &out, rule, "file-write*");
        for (self.read) |rule| try profileRule(arena, &out, rule, "file-read*");
        for (self.fixed) |path| {
            try out.appendSlice(arena, "(deny file-write* (subpath ");
            try quote(arena, &out, path);
            try out.appendSlice(arena, "))\n");
            // A rename of a directory above the path moves the path out of the rule.
            var parent = std.fs.path.dirname(path);
            while (parent) |dir| : (parent = std.fs.path.dirname(dir)) {
                if (dir.len <= 1) {
                    break;
                }
                try out.appendSlice(arena, "(deny file-write-unlink (literal ");
                try quote(arena, &out, dir);
                try out.appendSlice(arena, "))\n");
            }
        }
        if (self.network == .none) {
            try out.appendSlice(arena, "(deny network*)\n");
        }
        return out.toOwnedSliceSentinel(arena, 0);
    }

    /// Tells the model what it may do.
    pub fn describe(self: *const Policy, arena: Allocator) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "A sandbox limits the tools and the commands.\n");
        try list(arena, &out, "- Writes are allowed only below: ", self.write, .allow, &.{});
        try list(arena, &out, "- Writes are not allowed below: ", self.write, .deny, self.fixed);
        try list(arena, &out, "- Reads are not allowed below: ", self.read, .deny, &.{});
        try list(arena, &out, "- But reads are allowed below: ", self.read, .allow, &.{});
        try out.print(arena, "- Network: {s}.\n", .{if (self.network == .open) "allowed" else "not allowed"});
        try out.appendSlice(arena, "- \"Operation not permitted\" from a command is the sandbox. Do not try to go around it; tell the user what you need.\n");
        return out.items;
    }

    fn list(arena: Allocator, out: *std.ArrayList(u8), title: []const u8, rules: []const Rule, effect: Effect, more: []const []const u8) Allocator.Error!void {
        var count: usize = 0;
        for (rules) |rule| {
            if (rule.effect == effect) {
                try out.appendSlice(arena, if (count == 0) title else ", ");
                try out.appendSlice(arena, rule.pattern);
                count += 1;
            }
        }
        for (more) |path| {
            try out.appendSlice(arena, if (count == 0) title else ", ");
            try out.appendSlice(arena, path);
            count += 1;
        }
        if (count > 0) {
            try out.append(arena, '\n');
        }
    }
};

/// What a core gives its tools.
pub const Sandbox = struct {
    policy: Policy,
    cwd: []const u8,
    /// The jig program, on a system where it can put a command in a kernel sandbox.
    launcher: ?[:0]const u8 = null,
    profile: [:0]const u8 = "",

    /// Whether the tools may have `access` to `path`. `path` can be relative.
    pub fn permits(self: *const Sandbox, io: Io, arena: Allocator, access: Access, path: []const u8) !bool {
        return self.policy.allows(access, try resolve(io, arena, self.cwd, path));
    }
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

/// The environment of a command: `env` without the variables that the policy hides.
pub fn environ(arena: Allocator, env: *const std.process.Environ.Map, policy: *const Policy) Allocator.Error!std.process.Environ {
    var shown: std.process.Environ.Map = .init(arena);
    for (env.keys(), env.values()) |name, value| {
        if (!policy.hides(name)) {
            try shown.put(name, value);
        }
    }
    return .{ .block = try shown.createPosixBlock(arena, .{}) };
}

pub const LaunchFailure = struct {
    stage: enum { sandbox, start },
    err: anyerror,
};

/// Runs `args` in the sandbox of the profile on `profile_fd`, in the place
/// of this process. Returns only when it fails, with the reason in `detail`.
pub fn launch(io: Io, arena: Allocator, args: []const []const u8, detail: *[]const u8) LaunchFailure {
    const profile = readProfile(io, arena) catch |err| return .{ .stage = .sandbox, .err = err };
    if (args.len == 0) {
        return .{ .stage = .sandbox, .err = error.MissingProgram };
    }
    enter(profile, detail) catch |err| return .{ .stage = .sandbox, .err = err };
    return .{ .stage = .start, .err = std.process.replace(io, .{ .argv = args }) };
}

fn readProfile(io: Io, arena: Allocator) ![:0]const u8 {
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

/// Makes the policy from `specs`, in order. The places of `jig` that the
/// specs protect stay closed to writes after every rule. A pattern that jig
/// cannot use adds a line to `problems` and is left out.
pub fn build(
    io: Io,
    arena: Allocator,
    specs: []const Spec,
    places: Places,
    jig: Jig,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!Policy {
    var protect: []const Protected = std.enums.values(Protected);
    var read: std.ArrayList(Rule) = .empty;
    var write: std.ArrayList(Rule) = .empty;
    var hide: std.ArrayList([]const u8) = .empty;
    var show: std.ArrayList([]const u8) = .empty;
    var network: Network = .open;
    for (specs) |spec| {
        try addRules(io, arena, &read, spec.read.allow, .allow, places, problems);
        try addRules(io, arena, &read, spec.read.deny, .deny, places, problems);
        try addRules(io, arena, &write, spec.write.allow, .allow, places, problems);
        try addRules(io, arena, &write, spec.write.deny, .deny, places, problems);
        try hide.appendSlice(arena, spec.env.hide);
        try show.appendSlice(arena, spec.env.show);
        network = spec.network orelse network;
        protect = spec.protect orelse protect;
    }
    std.mem.sort(Rule, read.items, {}, weaker);
    std.mem.sort(Rule, write.items, {}, weaker);

    var closed: std.ArrayList([]const u8) = .empty;
    for (protect) |which| {
        const path = switch (which) {
            .config => jig.config,
            .sessions => jig.sessions,
            .program => jig.program,
        } orelse continue;
        // A path that cannot be resolved stays closed as it was given.
        try closed.append(arena, resolve(io, arena, places.cwd, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => path,
        });
    }
    return .{ .read = read.items, .write = write.items, .fixed = closed.items, .network = network, .hide = hide.items, .show = show.items };
}

fn addRules(
    io: Io,
    arena: Allocator,
    rules: *std.ArrayList(Rule),
    patterns: []const []const u8,
    effect: Effect,
    places: Places,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    for (patterns) |given| {
        const pattern = absolute(io, arena, given, places) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const why = switch (err) {
                    error.Empty => "it is empty",
                    error.BadCharacter => "it has a quote or a control character",
                    error.NoHome => "HOME is not set",
                    else => @errorName(err),
                };
                try problems.append(arena, try std.fmt.allocPrint(arena, "the sandbox pattern {s} is not used: {s}", .{ given, why }));
                continue;
            },
        };
        try rules.append(arena, .{ .pattern = pattern, .effect = effect });
    }
}

const wildcards = "*?";

fn fixedLength(pattern: []const u8) usize {
    return std.mem.indexOfAny(u8, pattern, wildcards) orelse pattern.len;
}

/// Sort order of the rules: the rule that decides comes later.
fn weaker(_: void, a: Rule, b: Rule) bool {
    const a_fixed = fixedLength(a.pattern);
    const b_fixed = fixedLength(b.pattern);
    if (a_fixed != b_fixed) {
        return a_fixed < b_fixed;
    }
    return a.effect == .allow and b.effect == .deny;
}

/// The pattern as an absolute path, with the directories before its first
/// wildcard resolved.
fn absolute(io: Io, arena: Allocator, given: []const u8, places: Places) ![]const u8 {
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
        text = try std.fs.path.join(arena, &.{ places.home orelse return error.NoHome, text[1..] });
    } else if (!std.fs.path.isAbsolute(text)) {
        text = try std.fs.path.join(arena, &.{ places.cwd, text });
    }
    const fixed = fixedLength(text);
    if (fixed == text.len) {
        return resolve(io, arena, places.cwd, text);
    }
    const cut = std.mem.lastIndexOfScalar(u8, text[0..fixed], '/').?;
    const head = try resolve(io, arena, places.cwd, if (cut == 0) "/" else text[0..cut]);
    return std.fmt.allocPrint(arena, "{s}{s}", .{ if (head.len == 1) "" else head, text[cut..] });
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
    while (std.mem.lastIndexOfScalar(u8, path[0..end], '/')) |slash| : (end = slash) {
        if (slash == 0) {
            break;
        }
        if (glob(pattern, path[0..slash])) {
            return true;
        }
    }
    return false;
}

/// Whether `pattern` matches all of `text`. `*` and `?` stay inside one path
/// part, `**` goes across parts, and `/**/` also matches one `/`.
pub fn glob(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) {
        return text.len == 0;
    }
    if (std.mem.startsWith(u8, pattern, "/**/")) {
        if (text.len == 0 or text[0] != '/') {
            return false;
        }
        if (glob(pattern[4..], text[1..])) {
            return true;
        }
        for (text[1..], 1..) |byte, index| {
            if (byte == '/' and glob(pattern[4..], text[index + 1 ..])) {
                return true;
            }
        }
        return false;
    }
    if (std.mem.startsWith(u8, pattern, "**")) {
        for (0..text.len + 1) |skip| {
            if (glob(pattern[2..], text[skip..])) {
                return true;
            }
        }
        return false;
    }
    switch (pattern[0]) {
        '*' => {
            for (0..text.len + 1) |skip| {
                if (glob(pattern[1..], text[skip..])) {
                    return true;
                }
                if (skip < text.len and text[skip] == '/') {
                    break;
                }
            }
            return false;
        },
        '?' => return text.len > 0 and text[0] != '/' and glob(pattern[1..], text[1..]),
        else => |byte| return text.len > 0 and text[0] == byte and glob(pattern[1..], text[1..]),
    }
}

fn profileRule(arena: Allocator, out: *std.ArrayList(u8), rule: Rule, operation: []const u8) Allocator.Error!void {
    try out.print(arena, "({s} {s} ", .{ @tagName(rule.effect), operation });
    const pattern = rule.pattern;
    if (fixedLength(pattern) == pattern.len) {
        try out.appendSlice(arena, "(subpath ");
        try quote(arena, out, pattern);
        try out.appendSlice(arena, "))\n");
        return;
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
                '.', '[', ']', '(', ')', '+', '^', '$', '|', '{', '}', '\\' => |byte| try out.appendSlice(arena, &.{ '\\', byte }),
                else => |byte| try out.append(arena, byte),
            }
            index += 1;
        }
    }
    try out.appendSlice(arena, "(/.*)?$\"))\n");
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

/// The path with every symbolic link followed. The end of the path does not
/// have to exist, and a link to nothing gives the place it names.
pub fn resolve(io: Io, arena: Allocator, cwd: []const u8, path: []const u8) ![]const u8 {
    const full = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(arena, &.{ cwd, path });
    return walk(io, arena, full, 0);
}

fn walk(io: Io, arena: Allocator, full: []const u8, depth: usize) ![]const u8 {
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
            current = std.fs.path.dirname(current) orelse "/";
            continue;
        }
        const next = try std.fs.path.join(arena, &.{ current, part });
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
            const from = if (std.fs.path.isAbsolute(target)) try arena.dupe(u8, target) else try std.fs.path.join(arena, &.{ current, target });
            current = try walk(io, arena, from, depth + 1);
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
    }

    fn arena(self: *Fixture) Allocator {
        return self.arena_state.allocator();
    }

    fn path(self: *Fixture, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ self.root, sub });
    }

    fn policy(self: *Fixture, specs: []const Spec, jig: Jig) !Policy {
        return build(testing.io, self.arena(), specs, .{ .cwd = self.root, .home = try self.path("home") }, jig, &self.problems);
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
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} against {s}\n", .{ case[0], case[1] });
        try testing.expectEqual(case[2], glob(case[0], case[1]));
    }
}

test "a pattern matches the path itself and what is below it, and no path that only starts with the same text" {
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

test "the rule with the longer fixed part wins, and a deny wins over an allow of the same length" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const root = fixture.root;

    // The order in the config must not matter.
    const forward = [_]Spec{.{ .write = .{
        .allow = &.{ ".", "keep/hole", "same" },
        .deny = &.{ "keep", "same", "**/.env" },
    } }};
    const backward = [_]Spec{ .{ .write = .{ .deny = &.{ "**/.env", "same", "keep" } } }, .{ .write = .{ .allow = &.{ "same", "keep/hole", "." } } } };
    for ([_][]const Spec{ &forward, &backward }) |specs| {
        const policy = try fixture.policy(specs, .{});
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
            try testing.expectEqual(case[1], policy.allows(.write, try std.fs.path.join(fixture.arena(), &.{ root, case[0] })));
        }
        try testing.expect(!policy.allows(.write, "/etc/hosts"));
    }
    try testing.expectEqual(0, fixture.problems.items.len);
}

test "a read rule denies a path and a narrower rule opens a part of it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const policy = try fixture.policy(&.{.{ .read = .{ .deny = &.{"~/.ssh"}, .allow = &.{"~/.ssh/known_hosts"} } }}, .{});
    try testing.expect(!policy.allows(.read, try fixture.path("home/.ssh/id_ed25519")));
    try testing.expect(policy.allows(.read, try fixture.path("home/.ssh/known_hosts")));
    try testing.expect(policy.allows(.read, try fixture.path("home/notes")));
}

test "no rule opens a protected place of jig to writes, and protect names the places that stay closed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const jig: Jig = .{ .config = try fixture.path("config"), .sessions = try fixture.path("state"), .program = try fixture.path("bin/jig") };
    const open: Spec = .{ .write = .{ .allow = &.{"/"} } };
    const all = try fixture.policy(&.{ open, .{ .write = .{ .allow = &.{ "config", "config/init.lua" } } } }, jig);
    try testing.expect(all.allows(.write, try fixture.path("other.txt")));
    for ([_][]const u8{ "config/init.lua", "config", "state/s.jsonl", "bin/jig" }) |sub| {
        errdefer std.debug.print("{s}\n", .{sub});
        try testing.expect(!all.allows(.write, try fixture.path(sub)));
    }
    // Reads follow the read rules alone.
    try testing.expect(all.allows(.read, try fixture.path("config/init.lua")));
    try testing.expect(all.allows(.read, try fixture.path("state/s.jsonl")));

    // The last call that sets it wins.
    const some = try fixture.policy(&.{ open, .{ .protect = &.{.config} }, .{ .protect = &.{ .sessions, .program } } }, jig);
    try testing.expect(some.allows(.write, try fixture.path("config/init.lua")));
    try testing.expect(!some.allows(.write, try fixture.path("state/s.jsonl")));
    try testing.expect(!some.allows(.write, try fixture.path("bin/jig")));

    const none = try fixture.policy(&.{ open, .{ .protect = &.{} } }, jig);
    try testing.expect(none.allows(.write, try fixture.path("bin/jig")));
}

test "a pattern through a symbolic link names the real place" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "real/inner");
    try fixture.tmp.dir.symLink(testing.io, "real", "link", .{ .is_directory = true });

    const policy = try fixture.policy(&.{.{ .write = .{ .allow = &.{ "link/inner", "link/*.txt" } } }}, .{});
    try testing.expect(policy.allows(.write, try fixture.path("real/inner/a")));
    try testing.expect(policy.allows(.write, try fixture.path("real/a.txt")));
    try testing.expect(!policy.allows(.write, try fixture.path("real/a.md")));
}

test "a pattern that cannot be used is reported and left out" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const policy = try build(testing.io, fixture.arena(), &.{.{ .write = .{ .allow = &.{ "", "a\"b", "~/x", "ok" } } }}, .{ .cwd = fixture.root }, .{}, &fixture.problems);
    try testing.expectEqual(1, policy.write.len);
    try testing.expectEqual(3, fixture.problems.items.len);
    try testing.expectEqualStrings("the sandbox pattern  is not used: it is empty", fixture.problems.items[0]);
    try testing.expectEqualStrings("the sandbox pattern a\"b is not used: it has a quote or a control character", fixture.problems.items[1]);
    try testing.expectEqualStrings("the sandbox pattern ~/x is not used: HOME is not set", fixture.problems.items[2]);
}

test "the last network setting wins and the default is open" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try testing.expectEqual(.open, (try fixture.policy(&.{.{}}, .{})).network);
    try testing.expectEqual(.none, (try fixture.policy(&.{ .{ .network = .none }, .{} }, .{})).network);
    try testing.expectEqual(.open, (try fixture.policy(&.{ .{ .network = .none }, .{ .network = .open } }, .{})).network);
}

test "a hidden variable is not shown unless a show pattern names it" {
    const policy: Policy = .{ .hide = &.{ "AWS_*", "TOKEN" }, .show = &.{"AWS_REGION"} };
    try testing.expect(policy.hides("AWS_SECRET_ACCESS_KEY"));
    try testing.expect(policy.hides("TOKEN"));
    try testing.expect(!policy.hides("AWS_REGION"));
    try testing.expect(!policy.hides("PATH"));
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
        try testing.expectEqualStrings(try fixture.path(case[1]), try resolve(io, arena, fixture.root, case[0]));
    }
    try testing.expectEqualStrings(try fixture.path("real/inner"), try resolve(io, arena, "/nowhere", try fixture.path("link/inner")));
    try testing.expect(std.meta.isError(resolve(io, arena, fixture.root, "loop-a/x")));
}

test "the profile lists the rules in their order, then the fixed paths and the network" {
    const policy: Policy = .{
        .write = &.{ .{ .pattern = "/work", .effect = .allow }, .{ .pattern = "/work/**/.env", .effect = .deny } },
        .read = &.{.{ .pattern = "/home/me/a \\b", .effect = .deny }},
        .fixed = &.{"/home/me/.config/jig"},
        .network = .none,
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        \\(version 1)
        \\(allow default)
        \\(deny file-write*)
        \\(allow file-write* (subpath "/work"))
        \\(deny file-write* (regex #"^/work/(.*/)?\.env(/.*)?$"))
        \\(deny file-read* (subpath "/home/me/a \\b"))
        \\(deny file-write* (subpath "/home/me/.config/jig"))
        \\(deny file-write-unlink (literal "/home/me/.config"))
        \\(deny file-write-unlink (literal "/home/me"))
        \\(deny file-write-unlink (literal "/home"))
        \\(deny network*)
        \\
    , try policy.profile(arena_state.allocator()));
}

test "the text for the model names where it can write, what is closed, and the network" {
    const policy: Policy = .{
        .write = &.{ .{ .pattern = "/work", .effect = .allow }, .{ .pattern = "/work/keep", .effect = .deny } },
        .read = &.{.{ .pattern = "/home/me/.ssh", .effect = .deny }},
        .fixed = &.{"/home/me/.config/jig"},
        .network = .none,
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const text = try policy.describe(arena_state.allocator());
    for ([_][]const u8{
        "- Writes are allowed only below: /work\n",
        "- Writes are not allowed below: /work/keep, /home/me/.config/jig\n",
        "- Reads are not allowed below: /home/me/.ssh\n",
        "- Network: not allowed.\n",
        "Operation not permitted",
    }) |part| {
        errdefer std.debug.print("{s}", .{text});
        try testing.expect(std.mem.indexOf(u8, text, part) != null);
    }
    try testing.expect(std.mem.indexOf(u8, text, "But reads") == null);
}

test "the environment of a command lacks the hidden variables" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .init(arena_state.allocator());
    try env.put("PATH", "/bin");
    try env.put("API_TOKEN", "secret");
    try env.put("API_URL", "http://x");
    const policy: Policy = .{ .hide = &.{"API_*"}, .show = &.{"API_URL"} };
    const made = try environ(arena_state.allocator(), &env, &policy);
    try testing.expectEqualStrings("/bin", made.getPosix("PATH").?);
    try testing.expectEqualStrings("http://x", made.getPosix("API_URL").?);
    try testing.expectEqual(null, made.getPosix("API_TOKEN"));
}
