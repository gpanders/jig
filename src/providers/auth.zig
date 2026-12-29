//! Provider credentials, kept separate from provider config. Lua specifies the
//! source; the secret itself comes from the credential file, an environment
//! variable or command stdout.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const http = @import("../net/http.zig");
const oauth = @import("../net/oauth.zig");
const config = @import("config.zig");

/// Where the credential of a provider comes from, besides the credential
/// file. Holds no secret.
pub const Source = struct {
    provider: []const u8,
    /// The program and arguments whose output is the credential.
    command: ?[]const []const u8 = null,
    /// The variable that holds the credential.
    env: ?[]const u8 = null,
};

/// The sources that jig starts with.
pub const default_sources = [_]Source{
    .{ .provider = "anthropic", .env = "ANTHROPIC_API_KEY" },
    .{ .provider = "openai", .env = "OPENAI_API_KEY" },
    .{ .provider = "google", .env = "GEMINI_API_KEY" },
    .{ .provider = "workers-ai", .env = "CLOUDFLARE_API_TOKEN" },
    .{ .provider = "cloudflare-ai-gateway", .env = "CLOUDFLARE_API_TOKEN" },
    .{ .provider = "deepgram", .env = "DEEPGRAM_API_KEY" },
};

/// One entry of the credential file.
pub const Stored = struct {
    kind: Kind = .none,
    vars: ?std.json.ArrayHashMap([]const u8) = null,

    pub const Kind = union(enum) {
        /// No credential stored in the file, only vars.
        none,
        key: []const u8,
        oauth: oauth.Grant,
    };

    pub fn jsonStringify(self: Stored, json: *std.json.Stringify) std.json.Stringify.Error!void {
        try json.beginObject();
        try json.objectField("type");
        try json.write(@tagName(self.kind));
        switch (self.kind) {
            .none => {},
            .key => |key| {
                try json.objectField("key");
                try json.write(key);
            },
            .oauth => |grant| {
                try json.objectField("oauth");
                try json.write(grant);
            },
        }
        if (self.vars) |vars| {
            try json.objectField("vars");
            try json.write(vars);
        }
        try json.endObject();
    }

    const Flat = struct {
        type: std.meta.Tag(Kind) = .none,
        key: ?[]const u8 = null,
        oauth: ?oauth.Grant = null,
        vars: ?std.json.ArrayHashMap([]const u8) = null,
    };

    pub fn jsonParse(
        gpa: Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!Stored {
        const flat = try std.json.innerParse(Flat, gpa, source, options);
        return .{
            .kind = switch (flat.type) {
                .none => .none,
                .key => .{ .key = flat.key orelse return error.MissingField },
                .oauth => .{ .oauth = flat.oauth orelse return error.MissingField },
            },
            .vars = flat.vars,
        };
    }
};

/// The credential file: entries by provider name.
pub const Store = std.json.ArrayHashMap(Stored);

pub const Terminal = struct {
    ctx: *anyopaque,
    echo: *const fn (ctx: *anyopaque, on: bool) void,

    fn setEcho(self: Terminal, on: bool) void {
        self.echo(self.ctx, on);
    }

    /// Prompt the user for input with an optional default value and optionally disabling echo.
    fn promptUser(
        self: Terminal,
        gpa: Allocator,
        in: *Io.Reader,
        out: *Io.Writer,
        default: ?[]const u8,
        secret: bool,
        comptime fmt: []const u8,
        args: anytype,
    ) ![]const u8 {
        if (secret) self.setEcho(false);
        defer if (secret) self.setEcho(true);

        try out.print(fmt, args);
        if (default) |v| try out.print(" (default {s})", .{v});
        try out.writeAll(": ");
        try out.flush();

        const line = try in.takeDelimiter('\n') orelse "";
        try out.writeAll("\n");
        return gpa.dupe(u8, std.mem.trim(u8, line, " \t\r"));
    }
};

/// The path of the credential file.
pub fn filePath(arena: Allocator, env: *const Environ.Map) error{ OutOfMemory, NoHome }![]const u8 {
    if (env.get("XDG_STATE_HOME")) |state| if (state.len > 0) {
        return Io.Dir.path.join(arena, &.{ state, "jig", "auth.json" });
    };
    const home = env.get("HOME") orelse return error.NoHome;
    return Io.Dir.path.join(arena, &.{ home, ".local", "state", "jig", "auth.json" });
}

pub const LoadError = error{ OutOfMemory, BadFile, Unreadable };

/// The entries of the file at `path`. No file is no entries.
pub fn load(arena: Allocator, io: Io, path: []const u8) LoadError!Store {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .{},
        else => return error.Unreadable,
    };
    return std.json.parseFromSliceLeaky(Store, arena, text, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadFile,
    };
}

// lint-ignore: J012 -- serializes in-process file locks on auth.json
var file_lock: Locked(void) = .init({});

fn lockFile(arena: Allocator, io: Io, path: []const u8) !Io.File {
    const dir_path = Io.Dir.path.dirname(path) orelse ".";
    _ = try Io.Dir.cwd().createDirPathStatus(io, dir_path, private_dir);
    const lock_path = try arena.print("{s}.lock", .{path});
    return Io.Dir.cwd().createFile(io, lock_path, .{
        .truncate = false,
        .lock = .exclusive,
        .permissions = private_file,
    });
}

/// Exclusive lock covering `path` across threads and concurrent jig processes.
pub const FileLock = struct {
    guard: Locked(void).Guard,
    file: Io.File,

    pub fn acquire(gpa: Allocator, io: Io, path: []const u8) !FileLock {
        // lint-ignore: J012 -- RAII guard transfers lock ownership to FileLock.release
        const guard = try file_lock.lockCancelable(io);
        errdefer guard.unlock(io);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        return .{ .guard = guard, .file = try lockFile(arena_state.allocator(), io, path) };
    }

    pub fn release(self: *FileLock, io: Io) void {
        self.file.close(io);
        // lint-ignore: J012 -- RAII guard released by FileLock.release
        self.guard.unlock(io);
        self.* = undefined;
    }
};

/// Replaces the entry for `key` in the file at `path` while the caller already
/// holds `FileLock`.
pub fn saveEntryLocked(
    gpa: Allocator,
    io: Io,
    path: []const u8,
    key: []const u8,
    entry: Stored,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try load(arena, io, path);
    try store.map.put(arena, try arena.dupe(u8, key), entry);
    try save(arena, io, path, store);
}

/// Replaces the entry for `key` in the file at `path`. Serializes updates
/// across threads and concurrent jig processes.
pub fn saveEntry(
    gpa: Allocator,
    io: Io,
    path: []const u8,
    key: []const u8,
    entry: Stored,
) !void {
    var guard: FileLock = try .acquire(gpa, io, path);
    defer guard.release(io);
    try saveEntryLocked(gpa, io, path, key, entry);
}

/// Removes the entry for `key` from the file at `path`. Returns whether an
/// entry existed.
pub fn removeEntry(gpa: Allocator, io: Io, path: []const u8, key: []const u8) !bool {
    var guard: FileLock = try .acquire(gpa, io, path);
    defer guard.release(io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try load(arena, io, path);
    if (!store.map.orderedRemove(key)) return false;
    try save(arena, io, path, store);
    return true;
}

/// Replaces the file at `path` with `store`, readable by its owner alone.
/// A crash leaves the old file.
pub fn save(arena: Allocator, io: Io, path: []const u8, store: Store) !void {
    const dir_path = Io.Dir.path.dirname(path) orelse ".";
    _ = try Io.Dir.cwd().createDirPathStatus(io, dir_path, private_dir);
    var text: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(store, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &text.writer);
    try text.writer.writeByte('\n');
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .permissions = private_file, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text.written());
    try file.file.sync(io);
    try file.replace(io);
}

const Permissions = Io.File.Permissions;
const private_file: Permissions = .fromMode(0o600);
const private_dir: Permissions = .fromMode(0o700);

pub const Options = struct {
    sources: []const Source = &default_sources,
    store: Store = .{},
    /// Environment map used for variables and auth commands (which run outside
    /// the sandbox).
    env: *const Environ.Map,
    /// The most that a command may take.
    timeout: Io.Duration = .fromSeconds(30),
    /// For the expiry of OAuth tokens, in milliseconds since the epoch.
    now_ms: i64,
    /// When true, command-backed sources return `pending = true` instead of running synchronously.
    defer_commands: bool = false,
};

/// A provider token resolving asynchronously from an auth command.
pub const Pending = struct {
    provider: []const u8,
    argv: []const []const u8,
    done: Latch = .{},
    state: Locked(State),

    const State = struct {
        arena: std.heap.ArenaAllocator,
        running: bool = false,
        generation: u64 = 0,
        result: Result = .{ .problem = "its auth command was stopped" },
        runner: ?*Commands = null,

        fn clone(self: *const State, gpa: Allocator) Allocator.Error!OwnedResult {
            return .{
                .result = switch (self.result) {
                    .token => |tok| .{ .token = try gpa.dupe(u8, tok) },
                    .problem => |reason| .{ .problem = try gpa.dupe(u8, reason) },
                },
                .generation = self.generation,
            };
        }
    };

    pub const Result = union(enum) {
        token: []const u8,
        problem: []const u8,
    };

    pub const OwnedResult = struct {
        result: Result,
        generation: u64 = 0,

        pub fn deinit(self: OwnedResult, gpa: Allocator) void {
            switch (self.result) {
                .token => |tok| gpa.free(tok),
                .problem => |reason| gpa.free(reason),
            }
        }
    };

    /// Whether this entry is backed by a live `Commands` runner that can re-run the command.
    pub fn canRefresh(self: *Pending, io: Io) bool {
        return self.state.load(io).runner != null;
    }

    /// Waits until the current command run finishes and returns an owned copy of its result.
    pub fn wait(self: *Pending, gpa: Allocator, io: Io) error{ OutOfMemory, Canceled }!OwnedResult {
        while (true) {
            if (try self.finished(gpa, io)) |owned| return owned;
            var woke: Io.Event = .unset;
            var on_done: Latch.Listener = .{ .event = &woke };
            self.done.listen(io, &on_done);
            defer self.done.unlisten(io, &on_done);
            try woke.wait(io);
        }
    }

    /// Returns an owned copy of the result, or null while the command runs.
    fn finished(self: *Pending, gpa: Allocator, io: Io) Allocator.Error!?OwnedResult {
        const guard = self.state.lock(io);
        defer guard.unlock(io);
        if (guard.value.running or !self.done.isSet()) return null;
        return try guard.value.clone(gpa);
    }

    /// Waits until the command finishes or `abort` is set. If the last attempt failed and a
    /// live runner is attached, starts a fresh attempt instead of returning the stale error.
    pub fn resolveOrAbort(
        self: *Pending,
        gpa: Allocator,
        io: Io,
        abort: *const Latch,
    ) error{ OutOfMemory, Aborted }!OwnedResult {
        const retry_runner: ?*Commands = blk: {
            const guard = self.state.lock(io);
            defer guard.unlock(io);
            if (!guard.value.running and self.done.isSet() and guard.value.result == .problem) {
                break :blk guard.value.runner;
            }
            break :blk null;
        };
        if (retry_runner) |runner| runner.trigger(self, .if_failed);
        return self.awaitOwned(gpa, io, abort);
    }

    /// Re-runs the auth command when the cached generation still matches `failed_generation`,
    /// coalescing concurrent refresh callers into one command execution.
    pub fn refreshOrAbort(
        self: *Pending,
        gpa: Allocator,
        io: Io,
        failed_generation: u64,
        abort: *const Latch,
    ) error{ OutOfMemory, Aborted }!OwnedResult {
        const runner: ?*Commands = self.state.load(io).runner;
        if (runner) |r| r.trigger(self, .{ .if_generation = failed_generation });
        return self.awaitOwned(gpa, io, abort);
    }

    fn awaitOwned(
        self: *Pending,
        gpa: Allocator,
        io: Io,
        abort: *const Latch,
    ) error{ OutOfMemory, Aborted }!OwnedResult {
        while (true) {
            if (abort.isSet()) return error.Aborted;
            if (try self.finished(gpa, io)) |owned| return owned;

            var woke: Io.Event = .unset;
            var on_done: Latch.Listener = .{ .event = &woke };
            var on_abort: Latch.Listener = .{ .event = &woke };
            self.done.listen(io, &on_done);
            defer self.done.unlisten(io, &on_done);
            abort.listen(io, &on_abort);
            defer abort.unlisten(io, &on_abort);
            woke.wait(io) catch return error.Aborted;
        }
    }

    /// Sets the result and wakes waiters.
    pub fn resolveNow(self: *Pending, io: Io, result: Result) void {
        const guard = self.state.lock(io);
        defer guard.unlock(io);
        guard.value.result = result;
        guard.value.running = false;
        guard.value.generation += 1;
        self.done.set(io);
    }
};

/// Runs provider auth commands concurrently in the background.
pub const Commands = struct {
    gpa: Allocator,
    io: Io,
    env: *const Environ.Map,
    timeout: Io.Duration,
    entries: []Pending,
    state: Locked(State) = .init(.{}),
    group: Io.Group = .init,
    stopped: Latch = .{},

    const State = struct {
        stopping: bool = false,
        on_failure: ?Failure = null,
    };

    pub const Failure = struct {
        ctx: *anyopaque,
        report: *const fn (ctx: *anyopaque, provider: []const u8, reason: []const u8) void,
    };

    const Trigger = union(enum) {
        always,
        if_failed,
        if_generation: u64,
    };

    /// Creates pending entries for command sources. When `providers` is non-null,
    /// only sources whose provider is in `providers` are included.
    pub fn init(
        gpa: Allocator,
        io: Io,
        env: *const Environ.Map,
        sources: []const Source,
        providers: ?[]const config.Provider,
        timeout: Io.Duration,
    ) Allocator.Error!Commands {
        var count: usize = 0;
        for (sources) |source| if (source.command != null and includesProvider(providers, source.provider)) {
            count += 1;
        };
        const entries = try gpa.alloc(Pending, count);
        var index: usize = 0;
        for (sources) |source| if (source.command) |argv| {
            if (!includesProvider(providers, source.provider)) continue;
            entries[index] = .{
                .provider = source.provider,
                .argv = argv,
                .state = .init(.{ .arena = .init(gpa) }),
            };
            index += 1;
        };
        return .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .timeout = timeout,
            .entries = entries,
        };
    }

    fn includesProvider(providers: ?[]const config.Provider, name: []const u8) bool {
        const list = providers orelse return true;
        for (list) |provider| {
            if (std.mem.eql(u8, provider.name, name)) return true;
        }
        return false;
    }

    pub fn deinit(self: *Commands) void {
        for (self.entries) |*entry| entry.state.inner.arena.deinit();
        self.gpa.free(self.entries);
        self.* = undefined;
    }

    pub fn find(self: *Commands, provider: []const u8) ?*Pending {
        for (self.entries) |*entry| {
            if (std.mem.eql(u8, entry.provider, provider)) return entry;
        }
        return null;
    }

    /// Starts running each command in the background. `on_failure` receives
    /// non-cancellation errors.
    pub fn start(self: *Commands, on_failure: ?Failure) void {
        {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.on_failure = on_failure;
            guard.value.stopping = false;
            for (self.entries) |*entry| {
                const entry_guard = entry.state.lock(self.io);
                defer entry_guard.unlock(self.io);
                entry_guard.value.runner = self;
            }
        }
        for (self.entries) |*entry| self.trigger(entry, .always);
    }

    /// Re-runs every configured auth command in the background to pick up renewed credentials.
    pub fn refresh(self: *Commands) void {
        for (self.entries) |*entry| self.trigger(entry, .always);
    }

    fn trigger(self: *Commands, entry: *Pending, when: Trigger) void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.stopping) return;

        const should_run = blk: {
            const entry_guard = entry.state.lock(self.io);
            defer entry_guard.unlock(self.io);
            const ok = !entry_guard.value.running and switch (when) {
                .always => true,
                .if_failed => entry.done.isSet() and entry_guard.value.result == .problem,
                .if_generation => |gen| entry_guard.value.generation == gen,
            };
            if (ok) {
                entry_guard.value.running = true;
                entry.done.clear(self.io);
            }
            break :blk ok;
        };
        if (!should_run) return;

        self.group.concurrent(self.io, runOne, .{ self, entry }) catch {
            const reason = "its auth command cannot run";
            {
                const entry_guard = entry.state.lock(self.io);
                defer entry_guard.unlock(self.io);
                entry_guard.value.result = .{ .problem = reason };
                entry_guard.value.running = false;
                entry_guard.value.generation += 1;
                entry.done.set(self.io);
            }
            if (guard.value.on_failure) |f| f.report(f.ctx, entry.provider, reason);
        };
    }

    /// Cancels and joins all running auth commands.
    pub fn stop(self: *Commands) void {
        {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.stopping = true;
        }
        self.stopped.set(self.io);
        self.group.cancel(self.io);
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.on_failure = null;
        for (self.entries) |*entry| {
            const entry_guard = entry.state.lock(self.io);
            defer entry_guard.unlock(self.io);
            entry_guard.value.runner = null;
            entry_guard.value.running = false;
            entry.done.set(self.io);
        }
    }

    fn finish(self: *Commands, entry: *Pending, next: Pending.Result, report_reason: ?[]const u8) void {
        {
            const entry_guard = entry.state.lock(self.io);
            defer entry_guard.unlock(self.io);
            _ = entry_guard.value.arena.reset(.retain_capacity);
            const arena = entry_guard.value.arena.allocator();
            entry_guard.value.result = switch (next) {
                .token => |tok| if (arena.dupe(u8, tok)) |copy|
                    .{ .token = copy }
                else |_|
                    .{ .problem = "out of memory" },
                .problem => |reason| if (arena.dupe(u8, reason)) |copy|
                    .{ .problem = copy }
                else |_|
                    .{ .problem = "out of memory" },
            };
            entry_guard.value.running = false;
            entry_guard.value.generation += 1;
            entry.done.set(self.io);
        }
        if (report_reason) |reason| {
            const failure = self.state.load(self.io).on_failure;
            if (failure) |f| f.report(f.ctx, entry.provider, reason);
        }
    }

    fn runOne(self: *Commands, entry: *Pending) void {
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const outcome = runCommand(
            scratch,
            self.io,
            .{ .env = self.env, .timeout = self.timeout, .now_ms = 0 },
            entry.provider,
            .empty,
            entry.argv,
            &self.stopped,
        ) catch |err| switch (err) {
            error.Canceled => {
                const entry_guard = entry.state.lock(self.io);
                defer entry_guard.unlock(self.io);
                entry_guard.value.running = false;
                entry.done.set(self.io);
                return;
            },
            error.OutOfMemory => {
                self.finish(entry, .{ .problem = "out of memory" }, "out of memory");
                return;
            },
        };
        if (outcome.problem) |reason| {
            self.finish(entry, .{ .problem = reason }, reason);
            return;
        }
        const tok = outcome.token.?;
        if (!http.isValue(tok)) {
            const reason = "its credential is not a valid header value";
            self.finish(entry, .{ .problem = reason }, reason);
            return;
        }
        self.finish(entry, .{ .token = tok }, null);
    }
};

/// The credential of each provider that has a source or an entry in the
/// file: from its command, else from the file, else from its variable.
pub fn resolve(
    arena: Allocator,
    io: Io,
    options: Options,
) Allocator.Error![]const config.Credential {
    var found: std.ArrayList(config.Credential) = .empty;
    for (options.sources) |source| {
        try found.append(
            arena,
            try resolveOne(arena, io, options, source.provider, source),
        );
    }
    for (options.store.map.keys()) |provider| {
        const known = for (found.items) |credential| {
            if (std.mem.eql(u8, credential.provider, provider)) break true;
        } else false;

        if (!known) {
            try found.append(
                arena,
                try resolveOne(arena, io, options, provider, .{ .provider = provider }),
            );
        }
    }
    return found.items;
}

fn resolveOne(
    arena: Allocator,
    io: Io,
    options: Options,
    provider: []const u8,
    source: Source,
) Allocator.Error!config.Credential {
    const stored: Stored = options.store.map.get(provider) orelse .{};

    const vars: std.array_hash_map.String([]const u8) = if (stored.vars) |vars|
        vars.map
    else
        .empty;

    if (source.command) |cmd| {
        if (options.defer_commands) {
            return .{ .provider = provider, .pending = true, .vars = vars };
        }
        return runCommand(arena, io, options, provider, vars, cmd, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return problem(arena, provider, "its auth command was stopped", .{}),
        };
    }

    switch (stored.kind) {
        .key => |key| return .{
            .provider = provider,
            .token = key,
            .vars = vars,
        },
        .oauth => |o| {
            if (o.expires) |expires| {
                if (expires <= options.now_ms) {
                    return problem(
                        arena,
                        provider,
                        "its OAuth token expired; run `jig auth login {s}`",
                        .{provider},
                    );
                }
            }

            return .{
                .provider = provider,
                .token = o.access,
                .vars = vars,
            };
        },
        .none => {},
    }

    if (source.env) |name| {
        if (options.env.get(name)) |value| {
            if (value.len > 0) {
                return .{
                    .provider = provider,
                    .token = value,
                    .vars = vars,
                };
            }
        }

        return absent(
            arena,
            provider,
            "{s} is not set; set it or run `jig auth login {s}`",
            .{ name, provider },
        );
    }

    return absent(
        arena,
        provider,
        "it has no credential; run `jig auth login {s}`",
        .{provider},
    );
}

fn absent(
    arena: Allocator,
    provider: []const u8,
    comptime format: []const u8,
    args: anytype,
) Allocator.Error!config.Credential {
    var credential = try problem(arena, provider, format, args);
    credential.missing = true;
    return credential;
}

fn problem(
    arena: Allocator,
    provider: []const u8,
    comptime format: []const u8,
    args: anytype,
) Allocator.Error!config.Credential {
    return .{ .provider = provider, .problem = try arena.print(format, args) };
}

fn runCommand(
    arena: Allocator,
    io: Io,
    options: Options,
    provider: []const u8,
    vars: std.array_hash_map.String([]const u8),
    argv: []const []const u8,
    stop: ?*Latch,
) error{ OutOfMemory, Canceled }!config.Credential {
    if (stop) |s| if (s.isSet()) return error.Canceled;
    var child: std.process.Child = undefined;
    var buffer: [3]Run.Done = undefined;
    var select: Io.Select(Run.Done) = .init(io, &buffer);
    defer select.cancelDiscard();

    const pid = pid: {
        // Recording an allocation's stack trace can drop a pending cancel request.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);

        break :pid Run.start(arena, io, options, argv, &child, &select);
    } catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return problem(arena, provider, "its auth command cannot run: {t}", .{err}),
    };

    // The reader ends only when every process that holds the output ends.
    var reaped = false;
    defer if (!reaped) killGroup(pid);

    if (stop) |s| {
        select.concurrent(.stopped, Latch.wait, .{ s, io, .none }) catch {
            return problem(arena, provider, "its auth command cannot run", .{});
        };
    }

    const result = switch (try select.await()) {
        .stopped => return error.Canceled,
        .late => |slept| {
            slept catch return error.Canceled;
            return problem(
                arena,
                provider,
                "its auth command did not end within {d} seconds",
                .{@as(f64, @floatFromInt(options.timeout.toMilliseconds())) / 1000},
            );
        },
        .ran => |ran| ran: {
            reaped = true;
            break :ran ran catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => return problem(
                    arena,
                    provider,
                    "its auth command cannot run: {t}",
                    .{err},
                ),
            };
        },
    };

    const failed = switch (result.term) {
        .exited => |code| code != 0,
        else => true,
    };

    if (failed) {
        const first = std.mem.sliceTo(std.mem.trim(u8, result.stderr, " \r\n"), '\n');
        return problem(
            arena,
            provider,
            "its auth command failed{s}{s}",
            .{ if (first.len > 0) ": " else "", first },
        );
    }

    const token = std.mem.trim(u8, result.stdout, " \r\n");
    if (token.len == 0) {
        return problem(arena, provider, "its auth command printed nothing", .{});
    }

    return .{
        .provider = provider,
        .token = token,
        .vars = vars,
    };
}

const Run = struct {
    const Done = union(enum) {
        ran: anyerror!std.process.RunResult,
        late: Io.Cancelable!void,
        stopped: bool,
    };

    const limit = 64 * 1024;

    /// Starts the command in a new process group and returns its id.
    fn start(
        arena: Allocator,
        io: Io,
        options: Options,
        argv: []const []const u8,
        child: *std.process.Child,
        select: *Io.Select(Done),
    ) !std.process.Child.Id {
        child.* = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = options.env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        });
        const pid = child.id.?;
        select.concurrent(.late, Io.sleep, .{ io, options.timeout, .awake }) catch |err| {
            child.kill(io);
            return err;
        };
        select.concurrent(.ran, collect, .{ arena, io, child }) catch |err| {
            child.kill(io);
            return err;
        };
        return pid;
    }

    fn collect(arena: Allocator, io: Io, child: *std.process.Child) anyerror!std.process.RunResult {
        defer child.kill(io);

        var buffer: Io.File.MultiReader.Buffer(2) = undefined;
        var reader: Io.File.MultiReader = undefined;
        reader.init(arena, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer reader.deinit();

        while (reader.fill(64, .none)) |_| {
            for (0..2) |index| {
                if (reader.reader(index).buffered().len > limit) return error.StreamTooLong;
            }
        } else |err| switch (err) {
            error.EndOfStream => {},
            else => |e| return e,
        }

        try reader.checkAnyError();
        const term = try child.wait(io);
        return .{
            .term = term,
            .stdout = try reader.toOwnedSlice(0),
            .stderr = try reader.toOwnedSlice(1),
        };
    }
};

fn killGroup(pid: std.process.Child.Id) void {
    // ziglint-ignore: Z026
    std.posix.kill(-pid, .KILL) catch {};
}

pub const usage =
    \\usage: jig auth login <provider|mcp:server>   authenticate a provider or MCP server
    \\       jig auth logout <provider|mcp:server>  remove stored credentials
    \\
;

fn reportLoadError(path: []const u8, out: *Io.Writer, err: anyerror) !u8 {
    switch (err) {
        error.BadFile => try out.print("Credential file {s} is not valid; fix or remove it\n", .{path}),
        error.Unreadable => try out.print("Cannot read the credential file {s}\n", .{path}),
        else => return err,
    }
    return 1;
}

fn promptVars(
    arena: Allocator,
    terminal: Terminal,
    input: *Io.Reader,
    out: *Io.Writer,
    template: []const u8,
    secret: bool,
    seen: *std.array_hash_map.String(void),
    vars: *std.json.ArrayHashMap([]const u8),
) !void {
    var it: config.VarIterator = .init(template);
    while (it.next()) |v| {
        if (try seen.fetchPut(arena, v.name, {}) != null) continue;
        const value = try terminal.promptUser(arena, input, out, v.fallback, secret, "Value of {s}", .{v.name});
        if (value.len > 0) try vars.map.put(arena, v.name, value);
    }
}

fn findCommand(sources: []const Source, provider: []const u8) ?[]const []const u8 {
    for (sources) |source| {
        if (std.mem.eql(u8, source.provider, provider)) return source.command;
    }
    return null;
}

fn runInteractiveCommand(
    arena: Allocator,
    io: Io,
    env: *const Environ.Map,
    provider: []const u8,
    argv: []const []const u8,
    out: *Io.Writer,
) !u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .inherit,
        .stdout = .pipe,
        .stderr = .inherit,
    }) catch |err| {
        try out.print("Auth command for {s} could not run: {t}\n", .{ provider, err });
        return 1;
    };
    defer child.kill(io);

    var buf: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buf);
    const stdout = reader.interface.allocRemaining(arena, .limited(Run.limit)) catch |err| {
        try out.print("Auth command for {s} failed to read output: {t}\n", .{ provider, err });
        return 1;
    };
    const term = child.wait(io) catch |err| {
        try out.print("Auth command for {s} failed: {t}\n", .{ provider, err });
        return 1;
    };
    const failed = switch (term) {
        .exited => |code| code != 0,
        else => true,
    };
    if (failed) {
        try out.print("Auth command for {s} failed\n", .{provider});
        return 1;
    }
    const token = std.mem.trim(u8, stdout, " \r\n");
    if (token.len == 0) {
        try out.print("Auth command for {s} printed no credential\n", .{provider});
        return 1;
    }
    if (!http.isValue(token)) {
        try out.print("Auth command for {s} printed an invalid credential\n", .{provider});
        return 1;
    }
    try out.print("Authenticated {s}\n", .{provider});
    return 0;
}

/// `jig auth` with `args`, the arguments after `auth`, on the credential
/// file at `path`. For command-backed providers, `login` runs the configured
/// command interactively; otherwise it reads the key from one line of `input`.
/// Returns the exit code: 2 for a wrong use.
pub fn command(
    arena: Allocator,
    io: Io,
    env: *const Environ.Map,
    path: []const u8,
    providers: []const config.ProviderEntry,
    sources: []const Source,
    args: []const []const u8,
    input: *Io.Reader,
    out: *Io.Writer,
    terminal: Terminal,
) !u8 {
    if (args.len != 2 or
        !(std.mem.eql(u8, args[0], "login") or std.mem.eql(u8, args[0], "logout")))
    {
        try out.writeAll(usage);
        return 2;
    }

    const provider = args[1];
    const auth_argv = findCommand(sources, provider);
    if (std.mem.eql(u8, args[0], "logout")) {
        const removed = removeEntry(arena, io, path, provider) catch |err| return reportLoadError(path, out, err);
        if (!removed) {
            if (auth_argv != null) {
                try out.print("{s} uses an auth command; log out with that tool directly\n", .{provider});
            } else {
                try out.print("No credential for {s} is stored\n", .{provider});
            }
            return 1;
        }
        try out.print("Removed credentials for {s}\n", .{provider});
        return 0;
    }

    if (auth_argv) |argv| {
        return runInteractiveCommand(arena, io, env, provider, argv, out);
    }

    _ = load(arena, io, path) catch |err| return reportLoadError(path, out, err);

    const key = terminal.promptUser(
        arena,
        input,
        out,
        null,
        true,
        "Key for {s}",
        .{provider},
    ) catch |err| switch (err) {
        error.StreamTooLong => {
            try out.writeAll("\nKey is too long\n");
            return 1;
        },
        else => |other| return other,
    };

    var vars: std.json.ArrayHashMap([]const u8) = .{};
    const provider_entry = for (providers) |p| {
        if (std.mem.eql(u8, p.name, provider)) break p;
    } else null;
    if (provider_entry) |entry| {
        var seen: std.array_hash_map.String(void) = .empty;
        try promptVars(arena, terminal, input, out, entry.url, false, &seen, &vars);
        for (entry.headers) |header| {
            try promptVars(arena, terminal, input, out, header.value, true, &seen, &vars);
        }
    }

    const kind: Stored.Kind = if (key.len > 0) .{ .key = try arena.dupe(u8, key) } else .none;
    if (kind == .none and vars.map.entries.len == 0) {
        try out.print("Nothing saved for {s}\n", .{provider});
        return 1;
    }

    saveEntry(arena, io, path, provider, .{
        .kind = kind,
        .vars = if (vars.map.entries.len > 0) vars else null,
    }) catch |err| return reportLoadError(path, out, err);
    try out.print("Stored credentials for {s} in {s}\n", .{ provider, path });
    return 0;
}

const testing = std.testing;

fn expectToken(credentials: []const config.Credential, provider: []const u8, token: []const u8) !void {
    for (credentials) |credential| if (std.mem.eql(u8, credential.provider, provider)) {
        errdefer std.debug.print("{s}: {?s}\n", .{ provider, credential.problem });
        return testing.expectEqualStrings(token, credential.token orelse return error.NoToken);
    };
    return error.NoProvider;
}

fn expectProblem(credentials: []const config.Credential, provider: []const u8, text: []const u8, missing: bool) !void {
    for (credentials) |credential| if (std.mem.eql(u8, credential.provider, provider)) {
        try testing.expectEqual(null, credential.token);
        try testing.expectEqual(missing, credential.missing);
        return testing.expectEqualStrings(text, credential.problem.?);
    };
    return error.NoProvider;
}

test "credential resolution prioritizes command over file over env var" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("CLOUD_TOKEN", "from-env");
    try env.put("EMPTY", "");

    var store: Store = .{};
    try store.map.put(
        arena,
        "commanded",
        .{
            .kind = .{
                .key = "from-file",
            },
        },
    );
    try store.map.put(
        arena,
        "filed",
        .{
            .kind = .{
                .key = "from-file",
            },
        },
    );
    try store.map.put(arena, "only-file", .{
        .kind = .{
            .oauth = .{
                .access = "access",
                .refresh = "r",
                .expires = 2000,
            },
        },
    });
    try store.map.put(
        arena,
        "expired",
        .{
            .kind = .{
                .oauth = .{
                    .access = "old",
                    .expires = 1000,
                },
            },
        },
    );

    const credentials = try resolve(arena, testing.io, .{
        .sources = &.{
            .{ .provider = "commanded", .command = &.{ "printf", "%s\\n", "$CLOUD_TOKEN" }, .env = "CLOUD_TOKEN" },
            .{ .provider = "filed", .env = "CLOUD_TOKEN" },
            .{ .provider = "env", .env = "CLOUD_TOKEN" },
            .{ .provider = "unset", .env = "NOT_SET" },
            .{ .provider = "empty", .env = "EMPTY" },
            .{ .provider = "nothing" },
        },
        .store = store,
        .env = &env,
        .now_ms = 1500,
    });
    try testing.expectEqual(8, credentials.len);
    try expectToken(credentials, "commanded", "$CLOUD_TOKEN");
    try expectToken(credentials, "filed", "from-file");
    try expectToken(credentials, "env", "from-env");
    try expectToken(credentials, "only-file", "access");
    try expectProblem(credentials, "unset", "NOT_SET is not set; set it or run `jig auth login unset`", true);
    try expectProblem(credentials, "empty", "EMPTY is not set; set it or run `jig auth login empty`", true);
    try expectProblem(credentials, "nothing", "it has no credential; run `jig auth login nothing`", true);
    try expectProblem(credentials, "expired", "its OAuth token expired; run `jig auth login expired`", false);
}

test "stored vars reach the credential whichever source gives the token" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("CLOUD_TOKEN", "from-env");

    var vars: std.json.ArrayHashMap([]const u8) = .{};
    try vars.map.put(arena, "ACCOUNT", "acct");
    var store: Store = .{};
    try store.map.put(
        arena,
        "commanded",
        .{ .kind = .{ .key = "from-file" }, .vars = vars },
    );
    try store.map.put(
        arena,
        "filed",
        .{ .kind = .{ .key = "from-file" }, .vars = vars },
    );
    try store.map.put(
        arena,
        "env",
        .{ .kind = .none, .vars = vars },
    );

    const credentials = try resolve(arena, testing.io, .{
        .sources = &.{
            .{ .provider = "commanded", .command = &.{ "printf", "from-command\\n" } },
            .{ .provider = "env", .env = "CLOUD_TOKEN" },
        },
        .store = store,
        .env = &env,
        .now_ms = 0,
    });
    try testing.expectEqual(3, credentials.len);
    try expectToken(credentials, "commanded", "from-command");
    try expectToken(credentials, "filed", "from-file");
    try expectToken(credentials, "env", "from-env");
    for (credentials) |credential| {
        try testing.expectEqualStrings(
            "acct",
            credential.vars.get("ACCOUNT") orelse return error.NoVar,
        );
    }
}

test "both Cloudflare providers take CLOUDFLARE_API_TOKEN by default" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("CLOUDFLARE_API_TOKEN", "cf");
    const credentials = try resolve(arena_state.allocator(), testing.io, .{ .env = &env, .now_ms = 0 });
    try expectToken(credentials, "workers-ai", "cf");
    try expectToken(credentials, "cloudflare-ai-gateway", "cf");
}

test "a command that fails, prints nothing or takes too long gives a problem and no token" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    const credentials = try resolve(arena, testing.io, .{
        .sources = &.{
            .{ .provider = "failed", .command = &.{ "/bin/sh", "-c", "echo 'no such item' >&2; exit 3" } },
            .{ .provider = "silent", .command = &.{"true"} },
        },
        .env = &env,
        .now_ms = 0,
    });
    try expectProblem(credentials, "failed", "its auth command failed: no such item", false);
    try expectProblem(credentials, "silent", "its auth command printed nothing", false);

    const timed_out = try resolve(arena, testing.io, .{
        .sources = &.{.{ .provider = "slow", .command = &.{ "sleep", "5" } }},
        .env = &env,
        .timeout = .fromMilliseconds(100),
        .now_ms = 0,
    });
    try expectProblem(timed_out, "slow", "its auth command did not end within 0.1 seconds", false);
}

test "deferred credential resolution skips commands while keeping stored vars and non-command sources" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("CLOUD_TOKEN", "from-env");

    var vars: std.json.ArrayHashMap([]const u8) = .{};
    try vars.map.put(arena, "ACCOUNT", "acct");
    var store: Store = .{};
    try store.map.put(arena, "commanded", .{ .kind = .{ .key = "from-file" }, .vars = vars });

    const credentials = try resolve(arena, testing.io, .{
        .sources = &.{
            .{ .provider = "commanded", .command = &.{"false"} },
            .{ .provider = "env", .env = "CLOUD_TOKEN" },
        },
        .store = store,
        .env = &env,
        .now_ms = 0,
        .defer_commands = true,
    });
    try testing.expectEqual(2, credentials.len);
    try testing.expectEqualStrings("commanded", credentials[0].provider);
    try testing.expect(credentials[0].pending);
    try testing.expectEqual(null, credentials[0].token);
    try testing.expectEqual(null, credentials[0].problem);
    try testing.expectEqualStrings("acct", credentials[0].vars.get("ACCOUNT").?);
    try expectToken(credentials, "env", "from-env");
}

test "async auth commands resolve tokens, validate header values, report failures, and stop cleanly" {
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    const Recorder = struct {
        const Self = @This();
        lock: Io.Mutex = .init,
        io: Io,
        gpa: Allocator,
        items: std.ArrayList([]u8) = .empty,

        fn deinit(self: *Self) void {
            for (self.items.items) |item| self.gpa.free(item);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }

        fn report(ctx: *anyopaque, provider: []const u8, reason: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            const text = self.gpa.print("{s}:{s}", .{ provider, reason }) catch return;
            self.items.append(self.gpa, text) catch self.gpa.free(text);
        }
    };

    var rec: Recorder = .{ .io = testing.io, .gpa = testing.allocator };
    defer rec.deinit();

    var commands: Commands = try .init(testing.allocator, testing.io, &env, &.{
        .{ .provider = "ok", .command = &.{ "printf", "from-cmd\\n" } },
        .{ .provider = "bad_val", .command = &.{ "printf", "a\\nb" } },
        .{ .provider = "fail", .command = &.{ "/bin/sh", "-c", "echo 'boom' >&2; exit 2" } },
    }, null, .fromSeconds(5));
    defer commands.deinit();
    commands.start(.{ .ctx = &rec, .report = Recorder.report });
    defer commands.stop();

    const ok = try commands.find("ok").?.wait(testing.allocator, testing.io);
    defer ok.deinit(testing.allocator);
    try testing.expectEqualStrings("from-cmd", ok.result.token);
    const bad = try commands.find("bad_val").?.wait(testing.allocator, testing.io);
    defer bad.deinit(testing.allocator);
    try testing.expectEqualStrings("its credential is not a valid header value", bad.result.problem);
    const fail = try commands.find("fail").?.wait(testing.allocator, testing.io);
    defer fail.deinit(testing.allocator);
    try testing.expectEqualStrings("its auth command failed: boom", fail.result.problem);

    commands.stop();
    try testing.expectEqual(2, rec.items.items.len);

    var stop_rec: Recorder = .{ .io = testing.io, .gpa = testing.allocator };
    defer stop_rec.deinit();
    for (0..5) |_| {
        var slow: Commands = try .init(testing.allocator, testing.io, &env, &.{
            .{ .provider = "slow", .command = &.{ "/bin/sh", "-c", "sleep 5; echo late" } },
        }, null, .fromSeconds(5));
        defer slow.deinit();
        const started = Io.Clock.awake.now(testing.io);
        slow.start(.{ .ctx = &stop_rec, .report = Recorder.report });
        slow.stop();
        const took = started.durationTo(Io.Clock.awake.now(testing.io));
        try testing.expect(took.toSeconds() < 4);
        const stopped = try slow.find("slow").?.wait(testing.allocator, testing.io);
        defer stopped.deinit(testing.allocator);
        try testing.expectEqualStrings("its auth command was stopped", stopped.result.problem);
    }
    try testing.expectEqual(0, stop_rec.items.items.len);
}

test "async auth commands retry after failure and refresh tokens on demand" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)];
    const token_file = try Io.Dir.path.join(arena, &.{ root, "token" });

    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    var commands: Commands = try .init(testing.allocator, testing.io, &env, &.{
        .{ .provider = "gw", .command = &.{ "/bin/sh", "-c", try arena.print("cat \"{s}\"", .{token_file}) } },
    }, null, .fromSeconds(5));
    defer commands.deinit();
    commands.start(null);
    defer commands.stop();

    const pending = commands.find("gw").?;
    const first = try pending.wait(testing.allocator, testing.io);
    defer first.deinit(testing.allocator);
    try testing.expect(first.result == .problem);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "token", .data = "fresh-1\n" });
    var abort: Latch = .{};
    const recovered = try pending.resolveOrAbort(testing.allocator, testing.io, &abort);
    defer recovered.deinit(testing.allocator);
    try testing.expectEqualStrings("fresh-1", recovered.result.token);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "token", .data = "fresh-2\n" });
    const refreshed = try pending.refreshOrAbort(testing.allocator, testing.io, recovered.generation, &abort);
    defer refreshed.deinit(testing.allocator);
    try testing.expectEqualStrings("fresh-2", refreshed.result.token);
    try testing.expect(refreshed.generation > recovered.generation);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "token", .data = "fresh-3\n" });
    commands.refresh();
    const reloaded = try pending.wait(testing.allocator, testing.io);
    defer reloaded.deinit(testing.allocator);
    try testing.expectEqualStrings("fresh-3", reloaded.result.token);
}

test "a wait for an auth command lasts until a new run of the command ends" {
    const Sim = @import("../testing/Sim.zig");
    var seeds = Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var pending: Pending = .{ .provider = "gw", .argv = &.{}, .state = .init(.{
            .arena = .init(testing.allocator),
            .running = true,
        }) };
        defer pending.state.inner.arena.deinit();
        var abort: Latch = .{};
        var with_abort = try io.concurrent(Pending.awaitOwned, .{ &pending, testing.allocator, io, &abort });
        defer if (with_abort.cancel(io)) |owned| owned.deinit(testing.allocator) else |_| {};
        var plain = try io.concurrent(Pending.wait, .{ &pending, testing.allocator, io });
        defer if (plain.cancel(io)) |owned| owned.deinit(testing.allocator) else |_| {};
        try io.sleep(.fromMilliseconds(1), .awake);

        pending.resolveNow(io, .{ .problem = "failed" });
        {
            const guard = pending.state.lock(io);
            defer guard.unlock(io);
            guard.value.running = true;
            pending.done.clear(io);
        }
        try io.sleep(.fromMilliseconds(1), .awake);
        pending.resolveNow(io, .{ .token = "fresh" });

        try testing.expectEqualStrings("fresh", (try with_abort.await(io)).result.token);
        try testing.expectEqualStrings("fresh", (try plain.await(io)).result.token);
    }
}

test "credential file entries are flat objects with a type field" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const path = try Io.Dir.path.join(arena, &.{ root, "auth.json" });

    var vars: std.json.ArrayHashMap([]const u8) = .{};
    try vars.map.put(arena, "ACCOUNT", "acct");
    var store: Store = .{};
    try store.map.put(arena, "key", .{ .kind = .{ .key = "secret" }, .vars = vars });
    try store.map.put(arena, "token", .{ .kind = .{ .oauth = .{ .access = "tok", .expires = 42 } } });
    try save(arena, testing.io, path, store);
    try testing.expectEqualStrings(
        \\{
        \\  "key": {
        \\    "type": "key",
        \\    "key": "secret",
        \\    "vars": {
        \\      "ACCOUNT": "acct"
        \\    }
        \\  },
        \\  "token": {
        \\    "type": "oauth",
        \\    "oauth": {
        \\      "access": "tok",
        \\      "expires": 42
        \\    }
        \\  }
        \\}
        \\
    , try tmp.dir.readFileAlloc(testing.io, "auth.json", arena, .limited(4096)));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "auth.json", .data =
        \\{
        \\  "reordered": { "vars": { "ACCOUNT": "acct" }, "key": "secret", "type": "key" },
        \\  "only-vars": { "vars": { "ACCOUNT": "acct" } }
        \\}
    });
    const read = try load(arena, testing.io, path);
    try testing.expectEqualStrings("secret", read.map.get("reordered").?.kind.key);
    try testing.expectEqualStrings("acct", read.map.get("reordered").?.vars.?.map.get("ACCOUNT").?);
    try testing.expect(read.map.get("only-vars").?.kind == .none);
    try testing.expectEqualStrings("acct", read.map.get("only-vars").?.vars.?.map.get("ACCOUNT").?);

    for ([_][]const u8{
        \\{ "a": { "type": "key" } }
        ,
        \\{ "a": { "type": "oauth", "key": "secret" } }
        ,
        \\{ "a": { "type": "password", "key": "secret" } }
    }) |text| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "auth.json", .data = text });
        try testing.expectError(error.BadFile, load(arena, testing.io, path));
    }
}

test "credential file is private, round-trips entries and defaults to empty" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const path = try Io.Dir.path.join(arena, &.{ root, "state", "jig", "auth.json" });

    try testing.expectEqual(0, (try load(arena, testing.io, path)).map.count());
    var store: Store = .{};
    var vars: std.json.ArrayHashMap([]const u8) = .{};
    try vars.map.put(arena, "ACCOUNT", "acct");
    try store.map.put(arena, "acme", .{ .kind = .{ .key = "secret" }, .vars = vars });
    try store.map.put(arena, "sub", .{ .kind = .{ .oauth = .{ .access = "a", .refresh = "r", .expires = 42 } } });
    try save(arena, testing.io, path, store);

    const read = try load(arena, testing.io, path);
    try testing.expectEqualStrings("secret", read.map.get("acme").?.kind.key);
    try testing.expectEqualStrings("acct", read.map.get("acme").?.vars.?.map.get("ACCOUNT").?);
    try testing.expectEqual(null, read.map.get("sub").?.vars);
    try testing.expect(read.map.get("sub").?.kind == .oauth);
    try testing.expectEqual(42, read.map.get("sub").?.kind.oauth.expires.?);

    const file_stat = try Io.Dir.cwd().statFile(testing.io, path, .{});
    try testing.expectEqual(0o600, file_stat.permissions.toMode() & 0o777);
    const dir_stat = try Io.Dir.cwd().statFile(testing.io, Io.Dir.path.dirname(path).?, .{});
    try testing.expectEqual(0o700, dir_stat.permissions.toMode() & 0o777);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "state/jig/auth.json", .data = "{ not json" });
    try testing.expectError(error.BadFile, load(arena, testing.io, path));
}

const Cli = struct {
    io: Io,
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    path: []const u8,
    out: Io.Writer.Allocating,
    env: Environ.Map,
    providers: []const config.ProviderEntry,
    sources: []const Source,

    fn init(self: *Cli, io: Io) !void {
        self.io = io;
        self.tmp = testing.tmpDir(.{});
        self.arena_state = .init(testing.allocator);
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try self.tmp.dir.realPath(io, &buffer)];
        self.path = try Io.Dir.path.join(self.arena_state.allocator(), &.{ root, "jig", "auth.json" });
        self.out = .init(testing.allocator);
        self.env = .init(testing.allocator);
        try self.env.put("PATH", "/usr/bin:/bin");
        self.providers = &.{};
        self.sources = &.{};
    }

    fn deinit(self: *Cli) void {
        self.env.deinit();
        self.out.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
        self.* = undefined;
    }

    fn run(self: *Cli, args: []const []const u8, typed: []const u8) !u8 {
        self.out.clearRetainingCapacity();
        var input: Io.Reader = .fixed(typed);
        return command(
            self.arena_state.allocator(),
            self.io,
            &self.env,
            self.path,
            self.providers,
            self.sources,
            args,
            &input,
            &self.out.writer,
            .{ .ctx = self, .echo = echo },
        );
    }

    fn echo(context: *anyopaque, on: bool) void {
        const self: *Cli = @ptrCast(@alignCast(context));
        // ziglint-ignore: Z026
        self.out.writer.writeAll(if (on) "[echo on]" else "[echo off]") catch {};
    }

    /// Whether the terminal echoed the answer to the first prompt that names `name`.
    fn echoed(self: *Cli, name: []const u8) !bool {
        const text = self.out.written();
        const at = std.mem.find(u8, text, name) orelse return error.NoPrompt;
        const on = std.mem.findLast(u8, text[0..at], "[echo on]");
        const off = std.mem.findLast(u8, text[0..at], "[echo off]") orelse return true;
        return on != null and on.? > off;
    }

    fn stored(self: *Cli) !Store {
        return load(self.arena_state.allocator(), self.io, self.path);
    }
};

test "jig auth login stores entered key while preserving other entries" {
    var cli: Cli = undefined;
    try cli.init(testing.io);
    defer cli.deinit();

    try testing.expectEqual(0, try cli.run(&.{ "login", "acme" }, "secret-one\n"));
    try testing.expectEqual(0, try cli.run(&.{ "login", "local" }, "  secret-two \r\n"));
    try testing.expect(std.mem.find(u8, cli.out.written(), "local") != null);
    // A second login replaces the key.
    try testing.expectEqual(0, try cli.run(&.{ "login", "acme" }, "secret-three"));

    const store = try cli.stored();
    try testing.expectEqual(2, store.map.count());
    try testing.expect(store.map.get("acme").?.kind == .key);
    try testing.expectEqualStrings("secret-three", store.map.get("acme").?.kind.key);
    try testing.expectEqualStrings("secret-two", store.map.get("local").?.kind.key);
    // The key is not shown.
    try testing.expect(std.mem.find(u8, cli.out.written(), "secret") == null);
}

test "jig auth login asks once for each var in the provider's url and headers" {
    var cli: Cli = undefined;
    try cli.init(testing.io);
    defer cli.deinit();
    cli.providers = &.{.{
        .name = "gw",
        .url = "https://gw.example/${ACCOUNT}/${ACCOUNT}/v1/",
        .headers = &.{
            .{ .name = "x-org", .value = "${ORG:-none}" },
            .{ .name = "x-team", .value = "${TEAM}" },
        },
    }};

    try testing.expectEqual(0, try cli.run(&.{ "login", "gw" }, "secret\nacct\n\nteam\n"));
    const prompts = cli.out.written();
    try testing.expectEqual(1, std.mem.count(u8, prompts, "ACCOUNT"));
    const account = std.mem.find(u8, prompts, "ACCOUNT").?;
    const org = std.mem.find(u8, prompts, "ORG").?;
    const team = std.mem.find(u8, prompts, "TEAM").?;
    try testing.expect(account < org and org < team);
    // A var in the url is no secret. The key and header vars may be.
    try testing.expect(!try cli.echoed("Key for gw"));
    try testing.expect(try cli.echoed("ACCOUNT"));
    try testing.expect(!try cli.echoed("ORG"));
    try testing.expect(!try cli.echoed("TEAM"));
    try testing.expect(std.mem.find(u8, prompts, "acct") == null);

    var entry = (try cli.stored()).map.get("gw").?;
    try testing.expectEqualStrings("secret", entry.kind.key);
    try testing.expectEqual(2, entry.vars.?.map.count());
    try testing.expectEqualStrings("acct", entry.vars.?.map.get("ACCOUNT").?);
    try testing.expectEqualStrings("team", entry.vars.?.map.get("TEAM").?);

    // A second login replaces the whole entry.
    try testing.expectEqual(0, try cli.run(&.{ "login", "gw" }, "other\n\n\n\n"));
    entry = (try cli.stored()).map.get("gw").?;
    try testing.expectEqualStrings("other", entry.kind.key);
    try testing.expectEqual(null, entry.vars);

    // Vars without a key are stored for a token from elsewhere.
    try testing.expectEqual(0, try cli.run(&.{ "login", "gw" }, "\nacct\n\n\n"));
    entry = (try cli.stored()).map.get("gw").?;
    try testing.expect(entry.kind == .none);
    try testing.expectEqualStrings("acct", entry.vars.?.map.get("ACCOUNT").?);

    // With no key and no vars, the stored entry stays.
    try testing.expectEqual(1, try cli.run(&.{ "login", "gw" }, "\n\n\n\n"));
    entry = (try cli.stored()).map.get("gw").?;
    try testing.expectEqualStrings("acct", entry.vars.?.map.get("ACCOUNT").?);
}

test "jig auth logout removes entry and prints usage on bad args" {
    var cli: Cli = undefined;
    try cli.init(testing.io);
    defer cli.deinit();

    _ = try cli.run(&.{ "login", "local" }, "key\n");
    try testing.expectEqual(0, try cli.run(&.{ "logout", "local" }, ""));
    try testing.expectEqual(0, (try cli.stored()).map.count());
    try testing.expectEqual(1, try cli.run(&.{ "logout", "local" }, ""));
    try testing.expect(std.mem.find(u8, cli.out.written(), "No credential") != null);

    try testing.expectEqual(1, try cli.run(&.{ "login", "local" }, "\n"));
    try testing.expectEqual(0, (try cli.stored()).map.count());
    for ([_][]const []const u8{ &.{}, &.{"login"}, &.{ "login", "a", "b" }, &.{ "dance", "a" } }) |args| {
        try testing.expectEqual(2, try cli.run(args, ""));
        try testing.expect(std.mem.find(u8, cli.out.written(), "jig auth login <provider|mcp:server>") != null);
    }
}

test "jig auth login runs configured auth command instead of prompting for a key" {
    var cli: Cli = undefined;
    try cli.init(testing.io);
    defer cli.deinit();
    cli.sources = &.{
        .{ .provider = "gw", .command = &.{ "printf", "secret-jwt\\n" } },
        .{ .provider = "broken", .command = &.{ "/bin/sh", "-c", "exit 1" } },
    };

    try testing.expectEqual(0, try cli.run(&.{ "login", "gw" }, ""));
    try testing.expect(std.mem.find(u8, cli.out.written(), "Authenticated gw") != null);
    try testing.expect(std.mem.find(u8, cli.out.written(), "Key for") == null);
    try testing.expect(std.mem.find(u8, cli.out.written(), "secret-jwt") == null);
    try testing.expectEqual(0, (try cli.stored()).map.count());

    try testing.expectEqual(1, try cli.run(&.{ "login", "broken" }, ""));
    try testing.expect(std.mem.find(u8, cli.out.written(), "Auth command for broken failed") != null);

    try testing.expectEqual(1, try cli.run(&.{ "logout", "gw" }, ""));
    try testing.expect(std.mem.find(u8, cli.out.written(), "uses an auth command") != null);
}

test "saveEntry and removeEntry preserve sibling entries and OAuth metadata" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const path = try Io.Dir.path.join(arena, &.{ root, "jig", "auth.json" });

    try saveEntry(testing.allocator, testing.io, path, "acme", .{ .kind = .{ .key = "k1" } });
    try saveEntry(testing.allocator, testing.io, path, "https://mcp.example/mcp", .{ .kind = .{ .oauth = .{
        .access = "tok-1",
        .refresh = "ref-1",
        .expires = 9999,
        .issuer = "https://auth.example",
        .resource = "https://mcp.example/mcp",
        .token_endpoint = "https://auth.example/token",
        .client_id = "cid-1",
        .token_auth_method = "none",
        .scope = "read",
    } } });

    const loaded = try load(arena, testing.io, path);
    try testing.expectEqual(2, loaded.map.count());
    try testing.expectEqualStrings("k1", loaded.map.get("acme").?.kind.key);
    const mcp_entry = loaded.map.get("https://mcp.example/mcp").?.kind.oauth;
    try testing.expectEqualStrings("tok-1", mcp_entry.access);
    try testing.expectEqualStrings("https://auth.example", mcp_entry.issuer.?);
    try testing.expectEqualStrings("cid-1", mcp_entry.client_id.?);

    try testing.expect(try removeEntry(testing.allocator, testing.io, path, "https://mcp.example/mcp"));
    try testing.expect(!try removeEntry(testing.allocator, testing.io, path, "https://mcp.example/mcp"));
    const after = try load(arena, testing.io, path);
    try testing.expectEqual(1, after.map.count());
    try testing.expectEqualStrings("k1", after.map.get("acme").?.kind.key);
}

test "the default sources name the built-in providers and their variables" {
    const expected = [_][2][]const u8{
        .{ "anthropic", "ANTHROPIC_API_KEY" },
        .{ "openai", "OPENAI_API_KEY" },
        .{ "google", "GEMINI_API_KEY" },
        .{ "workers-ai", "CLOUDFLARE_API_TOKEN" },
        .{ "cloudflare-ai-gateway", "CLOUDFLARE_API_TOKEN" },
        .{ "deepgram", "DEEPGRAM_API_KEY" },
    };
    try testing.expectEqual(expected.len, default_sources.len);
    for (default_sources, expected) |source, want| {
        try testing.expectEqualStrings(want[0], source.provider);
        try testing.expectEqualStrings(want[1], source.env.?);
        try testing.expectEqual(null, source.command);
    }
}
