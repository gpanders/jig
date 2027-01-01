const std = @import("std");
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const owned = @import("../base/owned.zig");
const Signals = @import("../base/Signals.zig");
const agents = @import("../prompt/agents.zig");
const FileCache = @import("../prompt/FileCache.zig");
const results = @import("../protocol/result.zig");
const provider = @import("../providers/provider.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const helpers = @import("../testing.zig");
const Registry = @import("registry.zig").Registry;
const staged = @import("staged.zig");

pub const Action = @import("../protocol/actions.zig").Available;
pub const content = @import("../protocol/content.zig");
pub const agent = @import("agent.zig");
pub const bash = @import("bash.zig");
pub const CallOutput = @import("CallOutput.zig");
pub const cd = @import("cd.zig");
pub const diff = @import("diff.zig");
pub const display = @import("display.zig");
pub const edit = @import("edit.zig");
pub const job = @import("job.zig");
pub const Jobs = job.Jobs;
pub const lua = @import("lua.zig");
pub const read = @import("read.zig");
pub const Runtime = @import("Runtime.zig");
pub const schema = @import("schema.zig");
pub const skill = @import("skill.zig");
pub const write = @import("write.zig");

/// The most lines and bytes of text that one call returns by default.
pub const max_output_lines = 2000;
pub const max_output_bytes = 50 * 1024;
/// The most bytes of a long output that a file keeps.
pub const max_spill_bytes = 64 * 1024 * 1024;
/// The most bytes of JSON state a continue stage may keep.
pub const max_continue_state_bytes = 256 * 1024;
/// Maximum continue stages in a single foreground call.
pub const max_foreground_stages: u32 = 1024;
/// Maximum continue stages in a single background job run.
pub const max_background_stages: u32 = 100_000;

/// `bytes` as a short size, such as `12 KB`.
pub fn sizeText(arena: Allocator, bytes: u64) Allocator.Error![]const u8 {
    if (bytes == 1) return arena.print("1 byte", .{});
    if (bytes < 1024) return arena.print("{d} bytes", .{bytes});
    if (bytes < 1024 * 1024) return arena.print("{d} KB", .{bytes / 1024});
    return arena.print("{d:.1} MB", .{@as(f64, @floatFromInt(bytes)) / (1024 * 1024)});
}
/// The largest file that edit changes.
pub const max_file_bytes = 64 * 1024 * 1024;

/// Pure OS handles and static agent/session configuration. Holds no live Core
/// pointers or mutable runtime services.
pub const Env = struct {
    io: std.Io,
    /// General-purpose allocator for tools that allocate and free dynamically.
    /// Null falls back to the call arena.
    gpa: ?Allocator = null,
    /// The environment of child processes.
    environ: std.process.Environ = .empty,
    /// Session, model and thinking metadata exposed to tool commands.
    metadata: Metadata = .{},
    /// Sandbox limits for the call. Null disables sandboxing.
    sandbox: ?*const sandbox.Sandbox = null,
    /// Skill directories and cache for the `skill` tool. Null disables skill loading.
    skills: ?Skills = null,
    /// Where a call can keep all of a long output. Null when it cannot.
    spill: ?Spill = null,
    /// Resource limits for the `lua` tool.
    lua: lua.Limits = .{},
    /// The depth of the calling agent in the agent tree. The root agent is at 0.
    depth: u32 = 0,
    /// Whether a restart can resume the calling agent's jobs. False for an agent
    /// without a journal on disk.
    resumable: bool = true,
    /// Signals the processes that tools start.
    signals: Signals = .os,

    pub const Skills = struct {
        dirs: []const []const u8,
        cache: *FileCache,
    };

    pub const Metadata = struct {
        request_usage: ?provider.Usage = null,
        /// The id of the session. Null when the session is not recorded.
        session: ?[]const u8 = null,
        /// The model of the call, as `provider/name`.
        model: ?[]const u8 = null,
        /// The thinking level of the call. Null for a model that does not reason.
        thinking: ?[]const u8 = null,
        /// The agent that made the call. Null outside an agent's run.
        agent: ?*const agents.Definition = null,
        /// The id of the agent that made the call. Null outside an agent's
        /// run.
        agent_id: ?[]const u8 = null,
        /// The working directory of the agent that made the call. Null
        /// outside an agent's run.
        cwd: ?[]const u8 = null,
        /// The id of the agent that started the agent of the call. Null for
        /// the root and outside an agent's run.
        parent: ?[]const u8 = null,

        /// Deep-copies all fields into `arena`.
        pub fn dupe(self: Metadata, arena: Allocator) Allocator.Error!Metadata {
            var out: Metadata = undefined;
            inline for (comptime std.meta.tags(std.meta.FieldEnum(Metadata))) |tag| {
                const name = @tagName(tag);
                @field(out, name) = switch (tag) {
                    .session, .model, .thinking, .agent_id, .cwd, .parent => if (@field(self, name)) |s|
                        try arena.dupe(u8, s)
                    else
                        null,
                    .request_usage => self.request_usage,
                    .agent => if (self.agent) |def| blk: {
                        const cloned = try arena.create(agents.Definition);
                        cloned.* = try def.dupe(arena);
                        break :blk cloned;
                    } else null,
                };
            }
            return out;
        }
    };

    pub const Spill = struct {
        /// The directory that holds `sub_path`.
        dir: std.Io.Dir,
        /// The directory of the files, made with the first file.
        sub_path: []const u8,
        /// The absolute path of the directory of the files, for the model.
        path: []const u8,
        /// The most bytes that a file keeps.
        max_bytes: u64 = max_spill_bytes,

        /// Deep-copies path slices into `allocator`.
        pub fn dupe(self: Spill, allocator: Allocator) Allocator.Error!Spill {
            const sub_path = try allocator.dupe(u8, self.sub_path);
            errdefer allocator.free(sub_path);
            const path = try allocator.dupe(u8, self.path);
            errdefer allocator.free(path);
            var out: Spill = undefined;
            inline for (comptime std.meta.tags(std.meta.FieldEnum(Spill))) |tag| {
                const name = @tagName(tag);
                @field(out, name) = switch (tag) {
                    .dir, .max_bytes => @field(self, name),
                    .sub_path => sub_path,
                    .path => path,
                };
            }
            return out;
        }

        /// Frees path slices previously cloned by `dupe` with `allocator`.
        pub fn deinit(self: Spill, allocator: Allocator) void {
            allocator.free(self.sub_path);
            allocator.free(self.path);
        }
    };

    /// Resolves `path`, expanding a leading `~` or `~/` from `HOME` and
    /// joining relative paths onto the agent's working directory.
    pub fn resolve(self: Env, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
        if (std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/")) {
            if (self.environ.getPosix("HOME")) |home| {
                if (home.len > 0) {
                    const rest = if (path.len > 2) path[2..] else "";
                    if (rest.len == 0) return std.Io.Dir.path.resolveAlloc(arena, &.{home});
                    return std.Io.Dir.path.resolveAlloc(arena, &.{ home, rest });
                }
            }
        }
        const cwd = self.metadata.cwd orelse return path;
        if (std.Io.Dir.path.isAbsolute(path)) return path;
        return std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, path });
    }

    /// Deep-copies borrowed slices and nested configs into `arena`.
    pub fn dupe(self: Env, arena: Allocator) Allocator.Error!Env {
        var out: Env = undefined;
        inline for (comptime std.meta.tags(std.meta.FieldEnum(Env))) |tag| {
            const name = @tagName(tag);
            @field(out, name) = switch (tag) {
                .io, .gpa, .environ, .depth, .resumable, .lua, .signals => @field(self, name),
                .sandbox => if (self.sandbox) |sb| blk: {
                    const cloned = try arena.create(sandbox.Sandbox);
                    cloned.* = try sb.dupe(arena);
                    break :blk cloned;
                } else null,
                .skills => if (self.skills) |s| blk: {
                    const dirs = try arena.alloc([]const u8, s.dirs.len);
                    for (s.dirs, dirs) |dir, *dst| dst.* = try arena.dupe(u8, dir);
                    break :blk .{ .dirs = dirs, .cache = s.cache };
                } else null,
                .spill => if (self.spill) |sp| try sp.dupe(arena) else null,
                .metadata => try self.metadata.dupe(arena),
            };
        }
        return out;
    }
};

/// Per-invocation execution channel: identity, cancellation, streaming, and
/// nested-call tracking.
pub const Call = struct {
    script: bool = false,
    /// The id of the call. Empty when the caller is not a model.
    call_id: []const u8 = "",
    /// Rendered one-line summary of the call, for background job labels. Empty when none.
    call_summary: []const u8 = "",
    /// Whether a UI shows nothing of the call.
    hidden: bool = false,
    abort: *Latch,
    /// Set when this call is stopped individually via `tool_stop` (in addition to `abort`).
    stopped: ?*const Latch = null,
    /// Set once a foreground call has been moved into a background job.
    detached: ?*const Latch = null,
    /// Shared restart coordination handle propagated down tool call chains so
    /// wait primitives can either checkpoint or unwind cleanly on restart.
    restart: ?*RestartPoint = null,
    in_background: bool = false,
    automatic: bool = false,
    /// Set when this call may register cooperative restart checkpoints on `restart`.
    checkpoint_wait: bool = false,
    /// Set when this call runs in the background.
    background: bool = false,
    job_id: ?u32 = null,
    /// Receives the detail of a failed call; the shared layer prefers it over the error name.
    detail: ?*?[]const u8 = null,
    /// Shows the output of the call to the user while it runs. Null when
    /// nothing shows it.
    output: ?Output = null,
    /// Reports live one-line progress for this running call. Null when
    /// nothing tracks it.
    progress: ?Progress = null,
    /// Reports nested tool calls made inside a tool. Null when nested calls
    /// are not streamed to UIs.
    nested: ?Nested = null,
    /// Shared monotonic sequence for nested call IDs minted under this call.
    nested_seq: ?*std.atomic.Value(u32) = null,
    /// Receives values while the call runs. Null when the caller passed none.
    callback: ?Callback = null,
    /// Receive the updates of a staged tool.
    receivers: []const staged.Receiver = &.{},
    /// The output that this call shares with the tool that extends it. Null
    /// when the call has its own output.
    written: ?*CallOutput = null,
    /// Serialized `CallOutput` carried from a previous continue stage.
    saved_output: ?[]const u8 = null,

    pub const RestartPoint = struct {
        pending: ?*const Latch = null,
        on_safe_wait: ?WaitHook = null,
        cooperate: ?CooperateHook = null,
        safe_waits: std.atomic.Value(u32) = .init(0),
        yielded: std.atomic.Value(bool) = .init(false),
        location: Locked(Location) = .init(.{}),

        const Location = struct {
            buf: [64]u8 = undefined,
            len: usize = 0,
        };

        pub const WaitHook = struct {
            ctx: *anyopaque,
            notify: *const fn (ctx: *anyopaque) void,
        };

        pub const CooperateHook = struct {
            ctx: *anyopaque,
            register: *const fn (ctx: *anyopaque) *const Latch,
        };

        pub fn isPending(self: *const RestartPoint) bool {
            const latch = self.pending orelse return false;
            return latch.isSet();
        }

        pub fn registerCheckpoint(self: *RestartPoint) ?*const Latch {
            const hook = self.cooperate orelse return null;
            return hook.register(hook.ctx);
        }

        pub fn enterSafeWait(self: *RestartPoint) void {
            _ = self.safe_waits.fetchAdd(1, .acq_rel);
            if (self.on_safe_wait) |hook| hook.notify(hook.ctx);
        }

        pub fn leaveSafeWait(self: *RestartPoint) void {
            const prev = self.safe_waits.fetchSub(1, .acq_rel);
            std.debug.assert(prev > 0);
        }

        pub fn inSafeWait(self: *const RestartPoint) bool {
            return self.safe_waits.load(.acquire) > 0;
        }

        pub fn didYield(self: *const RestartPoint) bool {
            return self.yielded.load(.acquire);
        }

        pub fn markYielded(self: *RestartPoint, io: std.Io, label: []const u8) void {
            const guard = self.location.lock(io);
            defer guard.unlock(io);
            if (guard.value.len == 0 and label.len > 0) {
                const len = @min(label.len, guard.value.buf.len);
                @memcpy(guard.value.buf[0..len], label[0..len]);
                guard.value.len = len;
            }
            self.yielded.store(true, .release);
        }

        pub fn where(self: *RestartPoint, io: std.Io, buf: *[64]u8) []const u8 {
            const guard = self.location.lock(io);
            defer guard.unlock(io);
            @memcpy(buf[0..guard.value.len], guard.value.buf[0..guard.value.len]);
            return buf[0..guard.value.len];
        }
    };

    /// Shows `text` after the output that the call showed before. It ends
    /// at the end of a line.
    pub fn show(self: Call, text: []const u8) void {
        const output = self.output orelse return;
        output.send(output.ctx, self.call_id, text);
    }

    /// Reports live one-line progress for this running call.
    pub fn setProgress(self: Call, tool: []const u8, text: []const u8) void {
        const progress = self.progress orelse return;
        progress.set(progress.ctx, self.call_id, tool, self.call_summary, text);
    }

    /// Returns the restart yield point when this call can unwind on restart.
    pub fn yieldPoint(self: Call) ?*RestartPoint {
        const point = self.restart orelse return null;
        return if (point.pending != null) point else null;
    }

    /// Registers a cooperative checkpoint wait on `restart` when enabled for
    /// this call, returning the preparation latch to wait on.
    pub fn registerCheckpointWait(self: Call) ?*const Latch {
        if (!self.checkpoint_wait) return null;
        const point = self.restart orelse return null;
        return point.registerCheckpoint();
    }

    pub fn nestedCall(self: Call) Call {
        var nested = self;
        nested.in_background = self.in_background or self.background;
        nested.background = false;
        nested.automatic = false;
        nested.detached = null;
        nested.job_id = null;
        nested.checkpoint_wait = false;
        nested.callback = null;
        nested.receivers = &.{};
        nested.written = null;
        nested.saved_output = null;
        return nested;
    }

    /// Copies call identity into `arena` for background execution and clears
    /// foreground-scoped pointers and sinks.
    pub fn backgroundCopy(self: Call, arena: Allocator) Allocator.Error!Call {
        var out: Call = undefined;
        inline for (comptime std.meta.tags(std.meta.FieldEnum(Call))) |tag| {
            const name = @tagName(tag);
            @field(out, name) = switch (tag) {
                .abort, .hidden, .script => @field(self, name),
                .background, .in_background => true,
                .automatic, .checkpoint_wait => false,
                .call_id => try arena.dupe(u8, self.call_id),
                .call_summary => try arena.dupe(u8, self.call_summary),
                .stopped, .detached, .restart, .job_id => null,
                .detail, .output, .progress, .nested, .nested_seq, .callback, .written, .saved_output => null,
                .receivers => &.{},
            };
        }
        return out;
    }
};

/// The function that the caller passed after the arguments.
pub const Callback = struct {
    ctx: *anyopaque,
    /// Passes a JSON value and waits for the answer.
    call: *const fn (ctx: *anyopaque, json: []const u8) Answer,

    pub const Answer = union(enum) {
        more,
        /// End the call with this JSON as its result.
        done: []const u8,
        aborted,
    };
};

/// Foreground-turn-exclusive capabilities. Always null in background jobs and
/// revoked as a unit when a foreground call detaches.
pub const Turn = struct {
    /// Changes the working directory of the agent that made the call. Null
    /// when the call cannot.
    cd: ?Cd = null,
    /// Sets the text of the activity that a UI shows while the turn goes on.
    /// Null when the call cannot.
    activity: ?Activity = null,
    /// Set when the user requests moving this running foreground call to a background job.
    detach: ?*Latch = null,
};

/// Error-detail slot for a built-in tool call.
pub const Detail = struct {
    slot: ?*?[]const u8 = null,

    pub fn set(self: Detail, text: []const u8) void {
        if (self.slot) |slot| slot.* = text;
    }

    pub fn print(self: Detail, comptime fmt: []const u8, arena: Allocator, args: anytype) Allocator.Error!void {
        const text = try arena.print(fmt, args);
        self.set(text);
    }
};

pub const Context = struct {
    env: Env,
    call: Call,
    /// Agent-scoped core runtime capabilities (`display`, `notify`, Lua runtime,
    /// store, agents, jobs, and tools registry). Null when unavailable.
    runtime: ?Runtime = null,
    /// Foreground-turn-exclusive capabilities. Null in background jobs.
    turn: ?Turn = null,

    pub const Metadata = Env.Metadata;
    pub const Skills = Env.Skills;
    pub const Spill = Env.Spill;
    pub const RestartPoint = Call.RestartPoint;

    /// Resolves `path`, expanding a leading `~` or `~/` from `HOME` and
    /// joining relative paths onto the agent's working directory.
    pub fn resolve(self: Context, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
        return self.env.resolve(arena, path);
    }

    /// Copies `self` into `arena` for background execution: deep-copies `env`,
    /// creates a background `call`, retains `runtime`, and drops `turn`.
    /// Pair a successful snapshot with `release`.
    pub fn snapshot(self: Context, arena: Allocator) Allocator.Error!Context {
        var out: Context = undefined;
        var retained_runtime = false;
        errdefer if (retained_runtime) out.runtime.?.release();
        inline for (@typeInfo(Context).@"struct".field_names) |name| {
            switch (@field(std.meta.FieldEnum(Context), name)) {
                .env => out.env = try self.env.dupe(arena),
                .call => out.call = try self.call.backgroundCopy(arena),
                .runtime => {
                    out.runtime = if (self.runtime) |rt| try rt.retain(arena) else null;
                    retained_runtime = out.runtime != null;
                },
                .turn => out.turn = null,
            }
        }
        return out;
    }

    /// Releases retained runtime resources owned by a snapshot context.
    pub fn release(self: *Context) void {
        if (self.runtime) |rt| {
            self.runtime = null;
            rt.release();
        }
    }

    /// Shows `text` after the output that the call showed before. It ends
    /// at the end of a line.
    pub fn show(self: Context, text: []const u8) void {
        self.call.show(text);
    }

    /// Reports live one-line progress for this running call.
    pub fn setProgress(self: Context, tool: []const u8, text: []const u8) void {
        self.call.setProgress(tool, text);
    }

    /// Returns the error-detail slot for this call.
    pub fn detail(self: Context) Detail {
        return .{ .slot = self.call.detail };
    }
};

/// Streams running tool output to the user. Copies retained text and never
/// blocks, so output may be dropped under backpressure.
pub const Output = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, call_id: []const u8, text: []const u8) void,
};

/// Reports live one-line progress for a running tool call. Copies retained
/// text and never blocks.
pub const Progress = struct {
    ctx: *anyopaque,
    set: *const fn (ctx: *anyopaque, call_id: []const u8, tool: []const u8, summary: []const u8, text: []const u8) void,
};

/// Inputs passed to a tool's `render_progress` callback.
pub const ProgressInfo = struct {
    summary: []const u8 = "",
    progress: []const u8 = "",
};

/// Access policy evaluated against registered and dynamically added tools.
/// Self-contained and copyable across background job and resume snapshots.
pub const Policy = struct {
    /// When non-null, only exact tool names in this slice are allowed.
    allow: ?[]const []const u8 = null,
    /// Exact tool names excluded even when `allow` is null.
    deny: []const []const u8 = &.{},
    /// Name prefixes excluded (for example `"agent__"` when depth is 0).
    deny_prefixes: []const []const u8 = &.{},

    /// Returns true when `name` is permitted by this policy.
    pub fn allows(self: Policy, name: []const u8) bool {
        if (self.allow) |names| {
            if (!containsName(names, name)) return false;
        }
        if (containsName(self.deny, name)) return false;
        for (self.deny_prefixes) |prefix| {
            if (std.mem.startsWith(u8, name, prefix)) return false;
        }
        return true;
    }

    /// Returns true when this policy allows every tool name unconditionally.
    pub fn isOpen(self: Policy) bool {
        return self.allow == null and self.deny.len == 0 and self.deny_prefixes.len == 0;
    }

    /// Deep-copies all slices and strings into `arena`.
    pub fn dupe(self: Policy, arena: Allocator) Allocator.Error!Policy {
        var out: Policy = undefined;
        inline for (@typeInfo(Policy).@"struct".field_names) |field_name| {
            switch (@field(std.meta.FieldEnum(Policy), field_name)) {
                .allow => out.allow = if (self.allow) |names| try dupeNames(arena, names) else null,
                .deny => out.deny = try dupeNames(arena, self.deny),
                .deny_prefixes => out.deny_prefixes = try dupeNames(arena, self.deny_prefixes),
            }
        }
        return out;
    }

    fn containsName(names: []const []const u8, name: []const u8) bool {
        for (names) |entry| {
            if (std.mem.eql(u8, entry, name)) return true;
        }
        return false;
    }

    fn dupeNames(arena: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
        if (names.len == 0) return &.{};
        const out = try arena.alloc([]const u8, names.len);
        for (names, out) |entry, *slot| slot.* = try arena.dupe(u8, entry);
        return out;
    }
};

/// The tools that a call may run itself, through the hooks of `registry`.
pub const Tools = struct {
    registry: *const Registry,
    /// Access policy checked for each tool lookup. Default allows every tool.
    policy: Policy = .{},
    /// How many calls above this one ran it through their tools.
    depth: u8 = 0,

    /// Copies `policy` into `arena` while keeping `registry` and `depth`.
    pub fn dupe(self: Tools, arena: Allocator) Allocator.Error!Tools {
        var out: Tools = undefined;
        inline for (@typeInfo(Tools).@"struct".field_names) |field_name| {
            switch (@field(std.meta.FieldEnum(Tools), field_name)) {
                .registry => out.registry = self.registry,
                .policy => out.policy = try self.policy.dupe(arena),
                .depth => out.depth = self.depth,
            }
        }
        return out;
    }

    /// The tool `name`, or null when there is none or the call may not run it.
    pub fn find(self: Tools, name: []const u8) ?*const Tool {
        if (!self.policy.allows(name)) return null;
        return self.registry.find(name);
    }

    /// Whether the call may run at least one tool in namespace `name`.
    pub fn hasNamespace(self: Tools, arena: Allocator, name: []const u8) bool {
        if (!self.registry.hasNamespace(name)) return false;
        if (self.policy.isOpen()) return true;
        for (self.registry.tools.keys()) |key| {
            if (Registry.memberOf(key, name) and self.policy.allows(key)) return true;
        }
        const more = self.registry.dynamic orelse return false;
        const listed = more.list(more.ctx, arena) catch return false;
        for (listed) |tool| {
            if (Registry.memberOf(tool.name, name) and self.policy.allows(tool.name)) return true;
        }
        return false;
    }
};

/// Moves an agent to the existing directory `cwd`, an absolute path.
pub const Cd = struct {
    ctx: *anyopaque,
    change: *const fn (ctx: *anyopaque, cwd: []const u8) anyerror!void,
};

/// Payload types for user-facing `display` items emitted through `Runtime`.
pub const Display = struct {
    pub const Item = struct {
        surface: ?[]const u8 = null,
        title: ?[]const u8 = null,
        mime: []const u8,
        data: []const u8,
        caption: ?[]const u8 = null,
        /// Set when the item shows lines of a file on disk.
        file: ?content.File = null,
    };
};

/// Sets the turn's activity text from any task.
pub const Activity = struct {
    ctx: *anyopaque,
    set: *const fn (ctx: *anyopaque, text: []const u8) void,
};

/// Sends a single notification to the user. Copies retained content.
pub const Notify = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, level: Level, text: []const u8) void,
    send_bundle: ?*const fn (ctx: *anyopaque, level: Level, content_bundle: content.Bundle, alert: ?Alert) void = null,

    pub const Level = enum { info, warning, err };

    pub const Alert = struct {
        title: ?[]const u8 = null,
        body: []const u8,
    };

    pub fn bundle(self: Notify, level: Level, content_bundle: content.Bundle, alert: ?Alert) void {
        if (self.send_bundle) |func| {
            func(self.ctx, level, content_bundle, alert);
        } else {
            const text = if (content_bundle.entries.len > 0)
                content_bundle.plainText()
            else if (alert) |a|
                a.body
            else
                "";
            self.send(self.ctx, level, text);
        }
    }
};

/// An image payload for a model.
pub const Image = content.Image;

/// Binary data that belongs in a result's structured value. The JSON of the
/// value leaves it out, so the journal and the UIs do not receive it.
pub const Binary = struct {
    /// Where the data belongs in the value.
    path: []const Step,
    media_type: []const u8,
    /// The bytes in Base64.
    data: []const u8,

    pub const Step = union(enum) { index: usize, field: []const u8 };
};

/// A tool call emitted while a parent tool runs, for UI display and journaling.
pub const CallEvent = struct {
    call_id: []const u8,
    parent_call_id: ?[]const u8 = null,
    name: []const u8,
    args_json: []const u8 = "",
    rendered: ?RenderedCall = null,
    hidden: bool = false,
    time: i64 = 0,
};

/// A completed tool call result emitted while a parent tool runs.
pub const ResultEvent = struct {
    call_id: []const u8,
    parent_call_id: ?[]const u8 = null,
    hidden: bool = false,
    is_error: bool = false,
    summary: content.Content = &.{},
    body: content.Body = &.{},
    details: []const u8 = "",
    time: i64 = 0,
    elapsed_ms: ?u64 = null,
};

/// Reports child tool call lifecycle events while a parent tool runs.
pub const Nested = struct {
    ctx: *anyopaque,
    on_call: *const fn (
        ctx: *anyopaque,
        call: CallEvent,
    ) void,
    on_start: *const fn (
        ctx: *anyopaque,
        call_id: []const u8,
        started_ms: i64,
        actions: []const Action,
    ) void,
    on_result: *const fn (
        ctx: *anyopaque,
        result: ResultEvent,
    ) void,
};

/// Structured details JSON recorded when a tool call is aborted.
pub const killed_aborted_details = "{\"killed\":\"aborted\"}";

pub const Result = struct {
    text: []const u8,
    has_result: bool = true,
    /// The part of `text` that the call did not show while it ran. Null when
    /// it showed nothing.
    rest: ?[]const u8 = null,
    /// The failure without the output before it. Null when the tool does not
    /// separate them.
    problem: ?[]const u8 = null,
    /// Spill file metadata when output exceeded inline limits.
    spilled: ?CallOutput.Spilled = null,
    /// True when output may be incomplete (for example, a child left the pipe open).
    incomplete: bool = false,
    /// Images sent after `text` to vision-capable models.
    images: []const Image = &.{},
    is_error: bool = false,
    details_json: []const u8 = "",
    /// Data left out of `details_json`. A script receives it with the value.
    binaries: []const Binary = &.{},
    summary: content.Content = &.{},
    body: content.Body = &.{},
    /// The JSON state of the call's next stage. A call whose advance returns it
    /// has not finished: `Tool.advance` runs the next stage from the state.
    next: ?[]const u8 = null,
    /// Serialized `CallOutput` accumulated before the next stage, or null when none.
    saved_output: ?[]const u8 = null,
    /// How a call of a staged tool ended. Null for other tools.
    ended: ?staged.Ended = null,

    /// Structured result JSON for the session journal, or empty when none applies.
    pub fn journalDetails(self: Result) []const u8 {
        for ([_][]const u8{ "", "{}", "null" }) |empty| {
            if (std.mem.eql(u8, self.details_json, empty)) return "";
        }
        return self.details_json;
    }

    /// The failure for a caller that already has the output.
    pub fn failure(self: Result) []const u8 {
        return self.problem orelse std.mem.trimStart(u8, self.rest orelse self.text, "\n");
    }
};

/// Ends a stage of a call with `state`, which the tool's next stage receives
/// as JSON. The state holds plain data only.
pub fn continueWith(arena: Allocator, state: anytype) Result {
    const json = std.json.Stringify.valueAlloc(arena, state, .{}) catch return fail(arena, "out of memory", .{});
    if (json.len > max_continue_state_bytes) {
        return fail(arena, "continue state exceeds {d} bytes", .{max_continue_state_bytes});
    }
    return .{ .text = "", .has_result = false, .next = json };
}

/// UI display of a tool call. `summary` is the collapsed line after the tool
/// name; `body` holds MIME-bundled parts shown above the result when open
/// (falls back to `summary` if empty).
pub const RenderedCall = struct {
    /// Display title overriding the tool name. Null uses the tool name.
    name: ?[]const u8 = null,
    /// Opaque UI icon name for this tool call, or null when unset.
    icon: ?[]const u8 = null,
    summary: content.Content,
    body: content.Body = &.{},
};

/// UI display of a tool result. `summary` is the collapsed one-line note;
/// `body` holds MIME-bundled parts shown when open.
pub const RenderedResult = struct {
    summary: content.Content = &.{},
    body: content.Body = &.{},
};

/// Context passed to tool renderers alongside the call arguments.
pub const RenderContext = struct {
    /// The working directory of the session.
    cwd: []const u8 = "",
    /// The id of the session. Null when the session is not recorded.
    session: ?[]const u8 = null,
    /// The tools whose renderers a render function may use. Null for every
    /// tool.
    tools: ?Tools = null,
    /// Whether the call asked to run in the background (`background = true`).
    background: bool = false,
    /// True while the call's arguments are partial (still streaming and may be incomplete).
    partial: bool = false,

    /// `path` from the working directory when it is below it, else as given.
    pub fn path(self: RenderContext, given: []const u8) []const u8 {
        const cwd = std.mem.trimEnd(u8, self.cwd, "/");
        if (cwd.len == 0 or !std.mem.startsWith(u8, given, cwd)) return given;
        const rest = given[cwd.len..];
        if (rest.len < 2 or rest[0] != '/') return given;
        return rest[1..];
    }

    /// `given` joined to the working directory when it is relative.
    pub fn absolute(self: RenderContext, arena: Allocator, given: []const u8) Allocator.Error![]const u8 {
        if (self.cwd.len == 0 or std.Io.Dir.path.isAbsolute(given)) return given;
        return std.Io.Dir.path.join(arena, &.{ self.cwd, given });
    }
};

/// Controls where a tool is offered to the model.
pub const Visibility = provider.ToolVisibility;

pub const Definition = provider.ToolDefinition;

pub const Set = provider.ToolSet;

/// Semantic hints describing a tool's effects, following MCP tool annotations.
/// Null fields are unspecified.
pub const Annotations = struct {
    title: ?[]const u8 = null,
    read_only: ?bool = null,
    destructive: ?bool = null,
    idempotent: ?bool = null,
    open_world: ?bool = null,
};

pub const Tool = struct {
    /// Distinguishes refreshable implementations after the registry reclaims them.
    generation: u64 = 0,
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
    /// Precomputed parameters schema with the `background` property added.
    background_parameters_json: ?[]const u8 = null,
    /// JSON Schema for Lua call results, or empty.
    result_json: []const u8 = "",
    /// Markdown guideline lines added to the system prompt while registered.
    prompt: []const []const u8 = &.{},
    /// Optional callback to adjust prompt guidelines from the full set of
    /// tools offered on a turn.
    prompt_for: ?*const fn (
        tool: *const Tool,
        arena: Allocator,
        base: []const []const u8,
        offered: Set,
    ) Allocator.Error![]const []const u8 = null,
    ctx: ?*anyopaque = null,
    /// Evaluates one stage with the original arguments and the accepted JSON state.
    advance: ?*const fn (
        tool: *const Tool,
        ctx: Context,
        arena: Allocator,
        args_json: []const u8,
        state_json: ?[]const u8,
    ) Result = null,
    execute: *const fn (
        tool: *const Tool,
        ctx: Context,
        arena: Allocator,
        args_json: []const u8,
    ) Result = firstAdvance,
    /// Runs one stage of a staged tool, which yields updates and returns shared
    /// results. Null for other tools.
    stage: ?staged.Execute = null,
    /// How a UI displays a call of a staged tool. Null, or a null return value,
    /// selects the default.
    format: ?*const fn (
        tool: *const Tool,
        ctx: RenderContext,
        arena: Allocator,
        args_json: []const u8,
    ) Allocator.Error!?results.Presentation.Setting = null,
    /// How a UI shows a call, or null when it shows nothing of the call: no
    /// arguments and no result. Without it, a UI shows the raw arguments.
    render_call: ?*const fn (
        tool: *const Tool,
        ctx: RenderContext,
        arena: Allocator,
        args_json: []const u8,
    ) Allocator.Error!?RenderedCall = null,
    /// How a UI shows a result of this tool that did not fail, from its text
    /// and details, or null when the stage result already sets how it displays.
    render_result: ?*const fn (
        tool: *const Tool,
        arena: Allocator,
        text: []const u8,
        details_json: []const u8,
    ) Allocator.Error!RenderedResult = null,
    /// How a UI shows a running call's live progress, or null for default UI rendering.
    render_progress: ?*const fn (
        tool: *const Tool,
        ctx: RenderContext,
        arena: Allocator,
        info: ProgressInfo,
    ) Allocator.Error!?content.Content = null,
    /// Semantic hints about the tool's effects.
    annotations: Annotations = .{},
    /// Whether calls may run as background jobs.
    background: bool = true,
    /// Whether the tool outputs values of its `result` type, such as events.
    /// Its signature then shows the function that receives them.
    callback: bool = false,
    /// Where this tool is offered to the model.
    visibility: Visibility = .both,
    /// Optional summary of the tool's namespace (the prefix before `__`).
    namespace_description: ?[]const u8 = null,
    collapse: bool = false,
    /// Opaque UI icon name for calls of this tool, or null when unset.
    icon: ?[]const u8 = null,
    /// The tool that this one took the place of. A registry sets it.
    previous: ?*const Tool = null,

    fn firstAdvance(self: *const Tool, ctx: Context, arena: Allocator, args: []const u8) Result {
        const dispatch = self.advance orelse return fail(arena, "{s} has no first stage", .{self.name});
        return dispatch(self, ctx, arena, args, null);
    }

    pub fn hasAdvance(self: *const Tool) bool {
        return self.advance != null;
    }

    /// Evaluates one stage without scheduling work or saving a checkpoint.
    pub fn evaluate(
        self: *const Tool,
        ctx: Context,
        arena: Allocator,
        args_json: []const u8,
        state: ?[]const u8,
    ) Result {
        if (self.advance) |dispatch| return dispatch(self, ctx, arena, args_json, state);
        if (state != null) return fail(arena, "{s} has no continue stage", .{self.name});
        return self.execute(self, ctx, arena, args_json);
    }

    pub fn run(self: *const Tool, ctx: Context, arena: Allocator, args_json: []const u8) Result {
        return self.drive(ctx, arena, args_json, null, null);
    }

    pub const Checkpoint = struct {
        state: []const u8,
        output: []const u8 = "",
    };

    pub fn resumeFrom(
        self: *const Tool,
        ctx: Context,
        arena: Allocator,
        args_json: []const u8,
        state_json: []const u8,
    ) Result {
        return self.drive(ctx, arena, args_json, .{ .state = state_json }, null);
    }

    pub fn runUntilOffer(self: *const Tool, ctx: Context, arena: Allocator, args: []const u8) Result {
        var caller = ctx;
        caller.call.automatic = true;
        return self.drive(caller, arena, args, null, null);
    }

    pub fn drive(
        self: *const Tool,
        ctx: Context,
        arena: Allocator,
        args_json: []const u8,
        restored: ?Checkpoint,
        owner: ?Jobs.Handle,
    ) Result {
        std.debug.assert(!(ctx.call.automatic and owner != null));
        if (ctx.call.abort.isSet()) return fail(arena, "interrupted", .{});
        var pending = if (restored) |saved|
            Result{
                .text = "",
                .has_result = false,
                .next = saved.state,
                .saved_output = if (saved.output.len > 0) saved.output else null,
            }
        else
            self.evaluate(ctx, arena, args_json, null);
        if (pending.next == null) return pending;
        defer if (owner) |handle| handle.endStages();
        var step_ctx = ctx;
        step_ctx.turn = null;
        var step_restart: Call.RestartPoint = .{
            .cooperate = if (ctx.call.restart) |rp| rp.cooperate else null,
        };
        if (owner != null) {
            step_ctx.call.restart = if (step_restart.cooperate != null) &step_restart else null;
        }

        const backing = ctx.env.gpa orelse arena;
        var scratch: std.heap.ArenaAllocator = .init(backing);
        defer scratch.deinit();
        var kept: ?[]u8 = null;
        defer if (kept) |state| backing.free(state);
        var kept_output: ?[]u8 = null;
        defer if (kept_output) |out| backing.free(out);

        const max_steps: u32 = if (owner != null) max_background_stages else max_foreground_stages;
        var steps: u32 = 0;

        while (pending.next) |state| {
            if (ctx.call.abort.isSet()) return fail(arena, "interrupted", .{});
            if (steps >= max_steps) {
                if (owner) |job_handle| job_handle.discardCheckpoint();
                return fail(arena, "tool exceeded maximum continue steps", .{});
            }
            steps += 1;
            const accepted = self.accept(owner, backing, pending, state) catch |err| {
                if (owner) |job_handle| job_handle.discardCheckpoint();
                return switch (err) {
                    error.ArgumentsTooLarge => fail(
                        arena,
                        "tool arguments exceed {d} bytes",
                        .{Jobs.max_restart_args_bytes},
                    ),
                    error.StateTooLarge => fail(arena, "continue state exceeds {d} bytes", .{max_continue_state_bytes}),
                    error.InvalidState => fail(arena, "invalid continue state", .{}),
                    error.MissingAdvance => fail(arena, "{s} has no continue stage", .{self.name}),
                    error.OutOfMemory => fail(arena, "out of memory", .{}),
                };
            };
            if (ctx.call.automatic and pending.has_result) {
                backing.free(accepted.state);
                if (accepted.output) |out| backing.free(out);
                if (kept == null) return pending;
                return owned.dupe(arena, pending) catch fail(arena, "out of memory", .{});
            }
            if (kept) |previous| backing.free(previous);
            if (kept_output) |previous| backing.free(previous);
            kept = accepted.state;
            kept_output = accepted.output;
            if (ctx.call.abort.isSet()) return fail(arena, "interrupted", .{});
            _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            step_ctx.call.saved_output = kept_output;
            pending = self.evaluate(step_ctx, scratch.allocator(), args_json, accepted.state);
        }
        return owned.dupe(arena, pending) catch fail(arena, "out of memory", .{});
    }

    const Accepted = struct {
        state: []u8,
        output: ?[]u8,
    };

    fn accept(
        self: *const Tool,
        owner: ?Jobs.Handle,
        backing: Allocator,
        result: Result,
        state: []const u8,
    ) (Jobs.Handle.SetNextError || error{ InvalidState, MissingAdvance })!Accepted {
        if (result.is_error) return error.InvalidState;
        if (!self.hasAdvance()) return error.MissingAdvance;
        if (state.len > max_continue_state_bytes) return error.StateTooLarge;
        if (!try std.json.validate(backing, state)) return error.InvalidState;
        const output = result.saved_output orelse "";
        if (output.len > CallOutput.max_saved_bytes) return error.StateTooLarge;
        if (output.len > 0 and !try std.json.validate(backing, output)) return error.InvalidState;
        const copy_state = try backing.dupe(u8, state);
        errdefer backing.free(copy_state);
        const copy_output: ?[]u8 = if (output.len > 0) try backing.dupe(u8, output) else null;
        errdefer if (copy_output) |buf| backing.free(buf);
        if (owner) |job_handle| try job_handle.setNext(copy_state, copy_output orelse "");
        return .{ .state = copy_state, .output = copy_output };
    }

    /// Reports whether calls of this tool take a `background` boolean flag
    /// that jig strips from their arguments at execution and render time.
    pub fn hasBackgroundFlag(self: *const Tool, arena: Allocator) Allocator.Error!bool {
        if (!self.background) return false;
        if (self.background_parameters_json != null) return true;
        const bg = try schema.backgroundSchema(arena, self.parameters_json);
        return bg.can_add or bg.is_boolean;
    }

    /// The tool's arguments schema with its `background` flag, as shown in Lua.
    pub fn luaParameters(self: *const Tool, arena: Allocator) Allocator.Error![]const u8 {
        if (!self.background) return self.parameters_json;
        return self.background_parameters_json orelse try schema.withBackground(arena, self.parameters_json);
    }

    pub fn definition(self: *const Tool, arena: Allocator) Allocator.Error!Definition {
        const lua_params = try self.luaParameters(arena);
        const params = try schema.forModel(arena, lua_params);
        return .{
            .description = self.description,
            .parameters_json = params,
            .lua_parameters_json = if (params.ptr == lua_params.ptr) "" else lua_params,
            .result_json = self.result_json,
            .prompt = self.prompt,
            .visibility = self.visibility,
            .background = self.background,
            .callback = self.callback,
            .namespace_description = self.namespace_description,
            .collapse = self.collapse,
        };
    }
};

const job_status = job.status_tool;
const job_output = job.output_tool;
const job_wait = job.wait_tool;
const job_stop = job.stop_tool;

/// The tool modules. Order sets the schema order.
pub const modules = .{ read, write, edit, bash, job_status, job_output, job_wait, job_stop, cd, display, skill, lua };

/// Whether `module` returns result data with at least one field.
fn hasResultData(comptime module: type) bool {
    if (!@hasDecl(module, "resultData")) return false;
    return @typeInfo(ResultData(module)).@"struct".field_names.len > 0;
}

/// Result data type returned by `module.resultData`.
fn ResultData(comptime module: type) type {
    return @typeInfo(@typeInfo(@TypeOf(module.resultData)).@"fn".return_type.?).error_union.payload;
}

fn validateExecuteParams(comptime Fn: type, comptime Args: type, comptime background: bool) void {
    const info = @typeInfo(Fn).@"fn";
    inline for (info.param_types) |maybe_type| {
        const param_type = maybe_type orelse @compileError("builtin execute parameters must have concrete types");
        if (param_type == Turn and background) {
            @compileError("tools requiring Turn must set .background = false");
        }
        switch (param_type) {
            Context, Env, Call, Runtime, ?Runtime, Turn, ?Turn, Detail, Allocator, Args => {},
            else => @compileError("unsupported builtin execute parameter type: " ++ @typeName(param_type)),
        }
    }
}

fn Builtin(comptime module: type) type {
    const background: bool = if (@hasField(@TypeOf(module.definition), "background"))
        module.definition.background
    else
        true;
    comptime validateExecuteParams(@TypeOf(module.definition.execute), module.definition.Args, background);
    return struct {
        const tool: Tool = .{
            .name = module.definition.name,
            .description = module.definition.description,
            .parameters_json = schema.schemaJson(module.definition.Args),
            .background_parameters_json = if (background)
                schema.schemaJsonWithBackground(module.definition.Args)
            else
                null,
            .result_json = if (hasResultData(module)) schema.schemaJson(ResultData(module)) else "",
            .prompt = if (@hasField(@TypeOf(module.definition), "prompt")) module.definition.prompt else &.{},
            .prompt_for = if (@hasDecl(module, "promptFor")) module.promptFor else null,
            .annotations = if (@hasField(@TypeOf(module.definition), "annotations"))
                module.definition.annotations
            else
                .{},
            .background = background,
            .visibility = if (@hasField(@TypeOf(module.definition), "visibility"))
                module.definition.visibility
            else
                .both,
            .namespace_description = if (@hasField(@TypeOf(module.definition), "namespace_description"))
                module.definition.namespace_description
            else
                null,
            .icon = if (@hasField(@TypeOf(module.definition), "icon"))
                module.definition.icon
            else
                null,
            .execute = run,
            .render_call = show,
            .render_result = showResult,
        };

        fn run(_: *const Tool, ctx: Context, arena: Allocator, args_json: []const u8) Result {
            return executeTool(module, ctx, arena, args_json);
        }

        fn show(
            _: *const Tool,
            ctx: RenderContext,
            arena: Allocator,
            args_json: []const u8,
        ) Allocator.Error!?RenderedCall {
            var render_ctx = ctx;
            if (tool.background and schema.mayHaveBackground(args_json)) {
                if (try tool.hasBackgroundFlag(arena)) {
                    if (schema.stripBackground(arena, args_json)) |stripped| {
                        render_ctx.background = stripped.background orelse false;
                    } else |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidBackground => {},
                    }
                }
            }
            if (std.json.parseFromSliceLeaky(
                module.definition.Args,
                arena,
                args_json,
                .{ .ignore_unknown_fields = true },
            )) |args| {
                const shown = try module.renderCall(arena, render_ctx, args);
                return if (@TypeOf(shown) == RenderedCall) shown else .{ .summary = shown };
            } else |_| {}
            if (ctx.partial) {
                if (try parseStreamingArgs(module.definition.Args, arena, args_json)) |args| {
                    const shown = try module.renderCall(arena, render_ctx, args);
                    return if (@TypeOf(shown) == RenderedCall) shown else .{ .summary = shown };
                }
                return .{ .summary = &.{} };
            }
            return .{ .summary = try content.text(arena, args_json) };
        }

        fn showResult(
            _: *const Tool,
            arena: Allocator,
            text: []const u8,
            details_json: []const u8,
        ) Allocator.Error!RenderedResult {
            if (comptime !hasResultData(module)) return module.renderResult(arena, text, .{});
            const data = std.json.parseFromSliceLeaky(
                module.Data,
                arena,
                details_json,
                .{ .ignore_unknown_fields = true },
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .body = try content.plainBody(arena, text) },
            };
            return module.renderResult(arena, text, data);
        }
    };
}

/// Best-effort parser for streaming partial tool arguments. Populates fields
/// present in `args_json` and fills missing required `schema.String` or
/// `schema.Array` fields with empty defaults when at least one required field
/// is already present. Returns null when the partial object cannot form a
/// meaningful preview yet.
pub fn parseStreamingArgs(comptime T: type, arena: Allocator, args_json: []const u8) Allocator.Error!?T {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (root != .object) return null;
    const obj = root.object;
    const info = @typeInfo(T).@"struct";
    comptime var required_count: usize = 0;
    inline for (info.field_types, info.field_attrs) |FieldType, attrs| {
        if (attrs.defaultValue(FieldType) == null) required_count += 1;
    }

    var out: T = undefined;
    var parsed_required: usize = 0;
    inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
        const default_val = attrs.defaultValue(FieldType);
        const parsed: ?FieldType = if (obj.get(name)) |val| blk: {
            const raw = try std.json.Stringify.valueAlloc(arena, val, .{});
            break :blk std.json.parseFromSliceLeaky(
                FieldType,
                arena,
                raw,
                .{ .ignore_unknown_fields = true },
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        } else null;
        if (parsed) |value| {
            @field(out, name) = value;
            if (default_val == null) parsed_required += 1;
        } else if (default_val) |def| {
            @field(out, name) = def;
        } else if (comptime isStreamingEmptyDefault(FieldType)) {
            @field(out, name) = streamingEmptyDefault(FieldType);
        } else {
            return null;
        }
    }
    if (required_count > 0 and parsed_required == 0) return null;
    return out;
}

fn isStreamingEmptyDefault(comptime F: type) bool {
    const info = @typeInfo(F);
    if (info != .@"struct" or info.@"struct".field_names.len != 1) return false;
    if (@hasField(F, "value") and @FieldType(F, "value") == []const u8) return true;
    if (@hasField(F, "items")) {
        const ptr = @typeInfo(@FieldType(F, "items"));
        if (ptr == .pointer and ptr.pointer.size == .slice) return true;
    }
    return false;
}

fn streamingEmptyDefault(comptime F: type) F {
    if (@hasField(F, "value") and @FieldType(F, "value") == []const u8) return .{ .value = "" };
    return .{ .items = &.{} };
}

/// The tools that jig has without an extension.
pub const builtin = blk: {
    var list: [modules.len]*const Tool = undefined;
    for (modules, 0..) |module, index| list[index] = &Builtin(module).tool;
    break :blk list;
};

/// The number of built-in tools offered directly to the model.
pub const builtin_model_count: usize = blk: {
    var count: usize = 0;
    for (builtin) |tool| {
        if (tool.visibility.inDirect()) count += 1;
    }
    break :blk count;
};

/// The definitions of `list` in order, in `arena`. A later tool replaces an
/// earlier one with its name.
pub fn definitionsOf(arena: Allocator, list: []const *const Tool) Allocator.Error!Set {
    var set: Set = .empty;
    try set.ensureTotalCapacity(arena, list.len);
    for (list) |tool| set.putAssumeCapacity(tool.name, try tool.definition(arena));
    return set;
}

fn invokeExecute(
    comptime module: type,
    ctx: Context,
    detail_slot: *?[]const u8,
    arena: Allocator,
    args: module.definition.Args,
) !@typeInfo(@typeInfo(@TypeOf(module.definition.execute)).@"fn".return_type.?).error_union.payload {
    const tool = module.definition;
    const ExecuteFn = @TypeOf(tool.execute);
    var call_args: std.meta.ArgsTuple(ExecuteFn) = undefined;
    inline for (@typeInfo(ExecuteFn).@"fn".param_types, 0..) |maybe_type, i| {
        const param_type = maybe_type.?;
        call_args[i] = switch (param_type) {
            Context => ctx,
            Env => ctx.env,
            Call => ctx.call,
            Runtime => ctx.runtime orelse {
                detail_slot.* = try arena.print("{s} is not available here", .{tool.name});
                return error.Unavailable;
            },
            ?Runtime => ctx.runtime,
            Turn => ctx.turn orelse {
                detail_slot.* = try arena.print("{s} is not available here", .{tool.name});
                return error.Unavailable;
            },
            ?Turn => ctx.turn,
            Detail => Detail{ .slot = detail_slot },
            Allocator => arena,
            tool.Args => args,
            else => unreachable,
        };
    }
    return @call(.auto, tool.execute, call_args);
}

fn executeTool(
    comptime module: type,
    ctx: Context,
    arena: Allocator,
    args_json: []const u8,
) Result {
    const tool = module.definition;
    var detail: ?[]const u8 = null;
    var inner = ctx;
    inner.call.detail = &detail;

    const args = std.json.parseFromSliceLeaky(
        tool.Args,
        arena,
        args_json,
        .{ .ignore_unknown_fields = true },
    ) catch |err| {
        const value = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            args_json,
            .{},
        ) catch |syntax| {
            return fail(
                arena,
                "invalid arguments for {s}: {s}",
                .{ tool.name, @errorName(syntax) },
            );
        };
        const text = (argumentError(tool.Args, arena, value, "") catch null) orelse @errorName(err);
        return fail(arena, "invalid arguments for {s}: {s}", .{ tool.name, text });
    };

    const output = invokeExecute(module, inner, &detail, arena, args) catch |err| {
        if (detail) |text| {
            return fail(arena, "{s}", .{text});
        }
        return fail(arena, "{s}: {s}", .{ tool.name, @errorName(err) });
    };

    if (@hasField(@TypeOf(output), "ended")) {
        if (output.ended) |ended| return ended.toolResult(arena) catch fail(arena, "out of memory", .{});
    }
    const is_error = if (@hasField(@TypeOf(output), "is_error")) output.is_error else false;
    const rest: ?[]const u8 = if (@hasField(@TypeOf(output), "rest")) output.rest else null;
    const problem: ?[]const u8 = if (@hasField(@TypeOf(output), "problem")) output.problem else null;
    const spilled: ?CallOutput.Spilled = if (@hasField(@TypeOf(output), "spilled")) output.spilled else null;
    const incomplete = if (@hasField(@TypeOf(output), "incomplete")) output.incomplete else false;
    if (is_error and !@hasField(@TypeOf(output), "details")) {
        return .{
            .text = output.text,
            .rest = rest,
            .problem = problem,
            .spilled = spilled,
            .incomplete = incomplete,
            .is_error = true,
            .body = content.plainBody(arena, output.text) catch &.{},
        };
    }

    const details_json, const shown: RenderedResult = if (comptime hasResultData(module)) blk: {
        const data = module.resultData(arena, output) catch null;
        const json = if (data) |found|
            std.json.Stringify.valueAlloc(arena, found, .{ .emit_null_optional_fields = false }) catch ""
        else
            "";
        const rendered: RenderedResult = if (data) |found|
            module.renderResult(arena, output.text, found) catch .{}
        else
            .{};
        break :blk .{ json, rendered };
    } else .{ "", module.renderResult(arena, output.text, .{}) catch .{} };
    const images = if (@hasField(@TypeOf(output), "images")) output.images else &.{};
    const body = withImages(arena, shown.body, images, output.text) catch shown.body;
    return .{
        .text = output.text,
        .rest = rest,
        .problem = problem,
        .spilled = spilled,
        .incomplete = incomplete,
        .is_error = is_error,
        .images = images,
        .details_json = details_json,
        .summary = shown.summary,
        .body = body,
    };
}

/// Names the first argument at `path` that does not match its schema type `T`.
fn argumentError(
    comptime T: type,
    arena: Allocator,
    value: std.json.Value,
    path: []const u8,
) Allocator.Error!?[]const u8 {
    if (@typeInfo(T) == .optional) {
        return if (value == .null) null else argumentError(@typeInfo(T).optional.child, arena, value, path);
    }
    if (@hasDecl(T, "Element")) {
        if (value == .array) {
            for (value.array.items, 0..) |item, index| {
                if (try argumentError(
                    T.Element,
                    arena,
                    item,
                    try arena.print("{s}[{d}]", .{ path, index }),
                )) |text| {
                    return text;
                }
            }
        }
    } else if (!@hasDecl(T, "expected")) {
        if (value != .object) {
            return try arena.print("{s} must be an object", .{
                if (path.len == 0) "the arguments" else path,
            });
        }
        const info = @typeInfo(T).@"struct";
        inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
            const field_path = if (path.len == 0)
                name
            else
                try arena.print("{s}.{s}", .{ path, name });
            if (value.object.get(name)) |field| {
                if (try argumentError(FieldType, arena, field, field_path)) |text| {
                    return text;
                }
            } else if (attrs.defaultValue(FieldType) == null) {
                return try arena.print("missing {s}", .{field_path});
            }
        }
        return null;
    }
    // The schema types parse only from JSON text.
    const json = try std.json.Stringify.valueAlloc(arena, value, .{});
    _ = std.json.parseFromSliceLeaky(T, arena, json, .{ .ignore_unknown_fields = true }) catch {
        return try arena.print("{s} must be {s}", .{ path, T.expected });
    };

    return null;
}

/// Records `path` as the detail of a failed call and returns `err`.
pub fn pathError(detail: Detail, arena: Allocator, path: []const u8, err: anytype) @TypeOf(err) {
    if (detail.slot) |slot| {
        slot.* = arena.print("{s}: {s}", .{ path, @errorName(err) }) catch null;
    }
    return err;
}

/// Why the sandbox refuses `access` to `path`, or null when it allows it.
pub fn refusal(
    env: Env,
    arena: Allocator,
    access: sandbox.Access,
    path: []const u8,
) Allocator.Error!?[]const u8 {
    const limits = env.sandbox orelse return null;
    const allowed = limits.permits(arena, env.io, access, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A path that cannot be resolved cannot be checked.
        else => return @errorName(err),
    };
    if (allowed) {
        return null;
    }
    return switch (access) {
        .read => "the sandbox does not allow a read here",
        .write => "the sandbox does not allow a write here",
    };
}

/// Fails, with the reason as the detail of the call, when the sandbox refuses `access` to `path`.
pub fn permit(
    env: Env,
    detail: Detail,
    arena: Allocator,
    access: sandbox.Access,
    path: []const u8,
) error{ OutOfMemory, SandboxDenied }!void {
    const reason = try refusal(env, arena, access, path) orelse return;
    try detail.print("{s}: {s}", arena, .{ path, reason });
    return error.SandboxDenied;
}

pub fn fail(arena: Allocator, comptime fmt: []const u8, args: anytype) Result {
    const text = arena.print(fmt, args) catch "out of memory";
    return plainResult(arena, text, true);
}

/// A result with no summary that shows the whole text once expanded. Failed
/// calls use it, so a tool's renderer cannot hide an error.
pub fn plainResult(arena: Allocator, text: []const u8, is_error: bool) Result {
    return .{
        .text = text,
        .is_error = is_error,
        .body = content.plainBody(arena, text) catch &.{},
    };
}

/// Appends image parts for `images` onto `body`. When `body` is empty and
/// `text` is non-empty, the first image part carries `text` as its `text/plain`
/// entry; otherwise each image part carries a short `[image: <subtype>]` fallback.
pub fn withImages(
    arena: Allocator,
    body: content.Body,
    images: []const Image,
    text: []const u8,
) Allocator.Error!content.Body {
    if (images.len == 0) return body;
    var parts: std.ArrayList(content.Part) = try .initCapacity(arena, body.len + images.len);
    parts.appendSliceAssumeCapacity(body);
    for (images, 0..) |img, index| {
        const caption = if (body.len == 0 and index == 0 and text.len > 0) text else null;
        parts.appendAssumeCapacity(try content.imagePart(arena, img.media_type, img.data, caption));
    }
    return parts.items;
}

/// Describes an image past the number that a model accepts.
pub const too_many_images =
    std.fmt.comptimePrint("[image left out: more than {d} images]", .{content.max_prompt_images});

/// Adds the Base64 image `data` to `images` if a model accepts it, and returns
/// a description. The bytes determine the type.
pub fn imageText(arena: Allocator, data: []const u8, images: *std.ArrayList(Image)) Allocator.Error![]const u8 {
    const unsupported = "[image left out: not a PNG, JPEG, GIF, or WebP image]";
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(data) catch return unsupported;
    if (size > content.max_image_bytes) {
        return arena.print("[image left out: larger than {d} MB]", .{content.max_image_bytes / (1024 * 1024)});
    }
    const media_type = blk: {
        const bytes = try arena.alloc(u8, size);
        defer arena.free(bytes);
        decoder.decode(bytes, data) catch return unsupported;
        break :blk content.imageType(bytes) orelse return unsupported;
    };
    if (images.items.len == content.max_prompt_images) {
        return too_many_images;
    }
    try images.append(arena, .{ .media_type = media_type, .data = data });
    return arena.print("[{s}, {s}]", .{ media_type, try sizeText(arena, size) });
}

/// Atomic file replacement or creation. A failed write leaves the original
/// file intact; replacements preserve existing permissions. Symlinks are
/// followed so targets (even dangling ones) are replaced or created without
/// unlinking the symlink itself.
pub const Target = struct {
    /// The directory that holds the file, open for the life of the target.
    dir: std.Io.Dir,
    name: []const u8,
    /// The absolute path of the file after links are followed.
    path: []const u8,
    /// The permissions of the file to replace, after `open` finds one.
    old: ?std.Io.File.Permissions = null,

    /// Follows the links in `path` to the file that it names.
    pub fn init(arena: Allocator, io: std.Io, path: []const u8) !Target {
        var current = path;
        for (0..32) |_| {
            // A trailing separator asks for a directory, which basename would drop.
            if (current.len > 0 and std.Io.Dir.path.isSep(current[current.len - 1])) {
                return error.IsDir;
            }
            const name = std.Io.Dir.path.basename(current);
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
                return error.IsDir;
            }
            const parent = std.Io.Dir.path.dirname(current) orelse ".";
            var dir = try std.Io.Dir.cwd().openDir(io, parent, .{});
            errdefer dir.close(io);
            const entry = dir.statFile(
                io,
                name,
                .{ .follow_symlinks = false },
            ) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (entry == null or entry.?.kind != .sym_link) {
                var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const real = buffer[0..try dir.realPath(io, &buffer)];
                return .{
                    .dir = dir,
                    .name = name,
                    .path = try std.Io.Dir.path.join(arena, &.{ real, name }),
                };
            }
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const link = buffer[0..try dir.readLink(io, name, &buffer)];
            current = if (std.Io.Dir.path.isAbsolute(link))
                try arena.dupe(u8, link)
            else
                try std.Io.Dir.path.join(arena, &.{ parent, link });
            dir.close(io);
        }
        return error.SymLinkLoop;
    }

    pub fn deinit(self: *Target, io: std.Io) void {
        self.dir.close(io);
        self.* = undefined;
    }

    /// Finds the file to replace, if there is one. Fails when it is not a
    /// writable regular file with one link.
    pub fn open(self: *Target, io: std.Io) !void {
        const entry = self.dir.statFile(
            io,
            self.name,
            .{ .follow_symlinks = false },
        ) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        switch (entry.kind) {
            .file => {},
            .directory => return error.IsDir,
            else => return error.NotRegularFile,
        }
        if (entry.permissions.toMode() & 0o222 == 0) return error.AccessDenied;
        // Replacing one link would split it from the others.
        if (entry.nlink > 1) return error.MultipleLinks;
        self.old = entry.permissions;
    }

    /// The content of the file to replace.
    pub fn read(self: *Target, arena: Allocator, io: std.Io, limit: std.Io.Limit) ![]u8 {
        return self.dir.readFileAlloc(io, self.name, arena, limit);
    }

    pub fn replace(self: *Target, io: std.Io, data: []const u8) !void {
        var file = try self.dir.createFileAtomic(io, self.name, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, data);
        // Set after creation because the creation mode is masked by the umask.
        if (self.old) |permissions| try file.file.setPermissions(io, permissions);
        try file.file.sync(io);
        try file.replace(io);
    }
};

/// Fails unless every body part of `result` is also read by the model,
/// so the journal stores it once.
pub fn expectStoredOnce(arena: Allocator, result: Result) !void {
    const parts = try content.splitForModel(arena, result.text, result.images, result.body);
    for (parts) |part| try testing.expect(part.audience != .ui_only);
}

/// Temporary directory used by the tool tests. Paths handed to the tools are
/// absolute, so the process working directory does not have to change.
pub const TestDir = struct {
    tmp: helpers.TempDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    abort: Latch = .{},
    stopped: ?*const Latch = null,
    detach: ?*Latch = null,
    sandbox: ?*const sandbox.Sandbox = null,
    jobs: ?*Jobs = null,
    output: ?Output = null,
    spill: ?Context.Spill = null,
    call_id: []const u8 = "",
    metadata: Context.Metadata = .{},
    environ: std.process.Environ = .empty,
    /// The built-in tools.
    registry: Registry,

    pub fn init(io: std.Io) !TestDir {
        var tmp: helpers.TempDir = try .init(io);
        errdefer tmp.cleanup();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena_state.deinit();

        var dir: TestDir = .{ .tmp = tmp, .arena_state = arena_state, .root = &.{}, .registry = undefined };
        dir.root = try dir.arena_state.allocator().dupe(u8, tmp.path());
        dir.registry = try .builtin(dir.arena_state.allocator());
        return dir;
    }

    pub fn deinit(self: *TestDir) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
        self.* = undefined;
    }

    pub fn arena(self: *TestDir) Allocator {
        return self.arena_state.allocator();
    }

    pub fn path(self: *TestDir, sub: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(self.arena(), &.{ self.root, sub });
    }

    /// Path relative to the process working directory.
    pub fn relative(self: *TestDir, sub: []const u8) ![]const u8 {
        var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = cwd_buf[0..try std.Io.Dir.cwd().realPath(self.tmp.io, &cwd_buf)];
        const target = try self.path(sub);
        return std.Io.Dir.path.relativeAllocPosix(self.arena(), cwd, cwd, target);
    }

    pub fn write(self: *TestDir, sub: []const u8, data: []const u8) ![]const u8 {
        if (std.Io.Dir.path.dirname(sub)) |parent| {
            try self.tmp.dir.createDirPath(self.tmp.io, parent);
        }
        try self.tmp.dir.writeFile(self.tmp.io, .{ .sub_path = sub, .data = data });
        return self.path(sub);
    }

    pub fn read(self: *TestDir, sub: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(self.tmp.io, sub, self.arena(), .limited(1 << 22));
    }

    pub fn call(self: *TestDir, name: []const u8, args: anytype) Result {
        const json = std.json.Stringify.valueAlloc(self.arena(), args, .{}) catch unreachable;
        return self.callJson(name, json);
    }

    pub fn callJson(self: *TestDir, name: []const u8, args_json: []const u8) Result {
        return self.registry.call(self.context(), self.arena(), name, args_json);
    }

    pub fn context(self: *TestDir) Context {
        return .{
            .env = .{
                .io = self.tmp.io,
                .gpa = testing.allocator,
                .environ = self.environ,
                .sandbox = self.sandbox,
                .spill = self.spill,
                .metadata = self.metadata,
            },
            .call = .{
                .abort = &self.abort,
                .stopped = self.stopped,
                .output = self.output,
                .call_id = self.call_id,
            },
            .runtime = .{
                .tools = .{ .registry = &self.registry },
                .direct_jobs = self.jobs,
            },
            .turn = if (self.detach != null) .{
                .detach = self.detach,
            } else null,
        };
    }
};

const testing = std.testing;

test "the read schema matches its expected JSON" {
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path, relative " ++
            "to the working directory or absolute.\"},\"offset\":{\"type\":\"integer\",\"description\":\"First " ++
            "line to read. Default: 1.\",\"minimum\":1},\"limit\":{\"type\":\"integer\",\"description\":\"How many " ++
            "lines to read. Default: 2000.\",\"minimum\":1}},\"required\":[\"path\"]}",
        builtin[0].parameters_json,
    );
}

test "builtin comptime background schemas match schema.withBackground" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (builtin) |tool| {
        const def = try tool.definition(arena);
        if (tool.background) {
            const expected = try schema.withBackground(arena, tool.parameters_json);
            try testing.expectEqualStrings(expected, def.parameters_json);
        } else {
            try testing.expectEqualStrings(tool.parameters_json, def.parameters_json);
        }
    }
}

test "each schema lists the tool's arguments and requires those without a default" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    inline for (modules, builtin) |module, tool| {
        const root = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            tool.parameters_json,
            .{},
        );
        try testing.expectEqualStrings("object", root.object.get("type").?.string);
        const properties = root.object.get("properties").?.object;
        var required: std.ArrayList([]const u8) = .empty;
        const info = @typeInfo(module.definition.Args).@"struct";
        try testing.expectEqual(info.field_names.len, properties.count());
        inline for (
            info.field_names,
            info.field_types,
            info.field_attrs,
            properties.keys(),
            properties.values(),
        ) |name, FieldType, attrs, key, property| {
            try testing.expectEqualStrings(name, key);
            try testing.expect(property.object.get("type") != null);
            try testing.expect(property.object.get("description").?.string.len > 0);
            if (attrs.defaultValue(FieldType) == null) {
                try required.append(arena, name);
            }
        }
        const listed = root.object.get("required").?.array.items;
        try testing.expectEqual(required.items.len, listed.len);
        for (required.items, listed) |name, value| {
            try testing.expectEqualStrings(name, value.string);
        }
    }
}

test "each tool with result data has a result schema with the fields of its data" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    inline for (modules, builtin) |module, tool| {
        if (comptime !hasResultData(module)) {
            try testing.expectEqualStrings("", tool.result_json);
        } else {
            const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, tool.result_json, .{});
            try testing.expectEqualStrings("object", root.object.get("type").?.string);
            const properties = root.object.get("properties").?.object;
            const names = @typeInfo(ResultData(module)).@"struct".field_names;
            try testing.expectEqual(names.len, properties.count());
            inline for (names, properties.keys()) |name, key| {
                try testing.expectEqualStrings(name, key);
            }
        }
    }
}

test "the definitions name the tools in order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const set = try definitionsOf(arena_state.allocator(), &builtin);
    const names = [_][]const u8{
        "read",
        "write",
        "edit",
        "bash",
        "job__status",
        "job__output",
        "job__wait",
        "job__stop",
        "cd",
        "display",
        "skill",
        "lua",
    };
    try testing.expectEqual(names.len, set.count());
    for (set.keys(), set.values(), names) |key, definition, name| {
        try testing.expectEqualStrings(name, key);
        try testing.expect(definition.description.len > 0);
    }
}

test "Context.snapshot clears turn-scoped callbacks, retains runtime, and survives freeing caller-owned buffers" {
    var snap_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer snap_arena.deinit();

    var abort: Latch = .{};
    var detail_slot: ?[]const u8 = null;
    const RuntimeSpy = struct {
        const Self = @This();
        refs: usize = 0,
        fn retain(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.refs += 1;
        }
        fn release(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.refs -= 1;
        }
    };
    var rt_spy: RuntimeSpy = .{};
    const Stubs = struct {
        fn activity(_: *anyopaque, _: []const u8) void {}
        fn cd(_: *anyopaque, _: []const u8) anyerror!void {}
        fn output(_: *anyopaque, _: []const u8, _: []const u8) void {}
        fn onCall(_: *anyopaque, _: CallEvent) void {}
        fn onStart(_: *anyopaque, _: []const u8, _: i64, _: []const Action) void {}
        fn onResult(_: *anyopaque, _: ResultEvent) void {}
    };

    var snap: Context = undefined;
    {
        var caller_arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer caller_arena.deinit();
        const caller = caller_arena.allocator();

        const def = try caller.create(agents.Definition);
        def.* = .{
            .name = try caller.dupe(u8, "helper"),
            .description = try caller.dupe(u8, "Helps"),
            .prompt = try caller.dupe(u8, "Be brief"),
            .path = try caller.dupe(u8, "/tmp/helper.md"),
        };
        const sb = try caller.create(sandbox.Sandbox);
        sb.* = .{ .cwd = try caller.dupe(u8, "/work"), .policy = .{} };

        const ctx: Context = .{
            .env = .{
                .io = testing.io,
                .gpa = testing.allocator,
                .environ = .empty,
                .sandbox = sb,
                .spill = .{
                    .dir = std.Io.Dir.cwd(),
                    .sub_path = try caller.dupe(u8, "spills"),
                    .path = try caller.dupe(u8, "/tmp/spills"),
                },
                .metadata = .{
                    .session = try caller.dupe(u8, "s1"),
                    .model = try caller.dupe(u8, "p/m"),
                    .thinking = try caller.dupe(u8, "high"),
                    .agent = def,
                    .agent_id = try caller.dupe(u8, "s1/1"),
                    .cwd = try caller.dupe(u8, "/work"),
                    .parent = try caller.dupe(u8, "s1"),
                },
            },
            .call = .{
                .abort = &abort,
                .detail = &detail_slot,
                .call_id = try caller.dupe(u8, "call-1"),
                .call_summary = try caller.dupe(u8, "echo hi"),
                .output = .{ .ctx = @ptrFromInt(8), .send = Stubs.output },
                .nested = .{
                    .ctx = @ptrFromInt(8),
                    .on_call = Stubs.onCall,
                    .on_start = Stubs.onStart,
                    .on_result = Stubs.onResult,
                },
            },
            .runtime = .{
                .ptr = &rt_spy,
                .agent_id = try caller.dupe(u8, "s1/1"),
                .vtable = &.{ .retain = RuntimeSpy.retain, .release = RuntimeSpy.release },
            },
            .turn = .{
                .activity = .{ .ctx = @ptrFromInt(8), .set = Stubs.activity },
                .cd = .{ .ctx = @ptrFromInt(8), .change = Stubs.cd },
            },
        };
        snap = try ctx.snapshot(snap_arena.allocator());
    }
    defer snap.release();

    try testing.expect(snap.call.background);
    try testing.expectEqual(@as(usize, 1), rt_spy.refs);
    try testing.expectEqualStrings("s1/1", snap.runtime.?.agent_id);
    try testing.expectEqual(null, snap.turn);
    try testing.expectEqual(null, snap.call.detail);
    try testing.expectEqual(null, snap.call.nested);
    try testing.expectEqual(null, snap.call.output);
    try testing.expectEqual(null, snap.call.progress);
    try testing.expectEqual(null, snap.call.job_id);
    try testing.expectEqualStrings("call-1", snap.call.call_id);
    try testing.expectEqualStrings("echo hi", snap.call.call_summary);
    try testing.expectEqualStrings("/work", snap.env.sandbox.?.cwd);
    try testing.expectEqualStrings("spills", snap.env.spill.?.sub_path);
    try testing.expectEqualStrings("/tmp/spills", snap.env.spill.?.path);
    try testing.expectEqualStrings("s1", snap.env.metadata.session.?);
    try testing.expectEqualStrings("p/m", snap.env.metadata.model.?);
    try testing.expectEqualStrings("high", snap.env.metadata.thinking.?);
    try testing.expectEqualStrings("helper", snap.env.metadata.agent.?.name);
    try testing.expectEqualStrings("s1/1", snap.env.metadata.agent_id.?);
    try testing.expectEqualStrings("/work", snap.env.metadata.cwd.?);
    try testing.expectEqualStrings("s1", snap.env.metadata.parent.?);

    snap.release();
    try testing.expectEqual(@as(usize, 0), rt_spy.refs);
    try testing.expectEqual(null, snap.runtime);
}

test "bad calls are error results" {
    var dir: TestDir = try .init(testing.io);
    defer dir.deinit();

    const unknown = dir.callJson("nope", "{}");
    try testing.expect(unknown.is_error);
    try testing.expect(std.mem.find(u8, unknown.text, "unknown tool") != null);

    try testing.expect(dir.callJson("read", "{").is_error);
    const calls = [_][3][]const u8{
        .{ "read", "[]", "invalid arguments for read: the arguments must be an object" },
        .{ "read", "{}", "invalid arguments for read: missing path" },
        .{ "read", "{\"path\":[\"a\"]}", "invalid arguments for read: path must be a string" },
        .{
            "read",
            "{\"path\":\"a\",\"offset\":0}",
            "invalid arguments for read: offset must be an integer of at least 1",
        },
        .{
            "read",
            "{\"path\":\"a\",\"limit\":0}",
            "invalid arguments for read: limit must be an integer of at least 1",
        },
        .{ "write", "{\"path\":\"a.txt\"}", "invalid arguments for write: missing content" },
        .{ "write", "{\"path\":5,\"content\":\"x\"}", "invalid arguments for write: path must be a string" },
        .{
            "edit",
            "{\"path\":\"a\",\"edits\":[{\"old\":\"\",\"new\":\"x\"}]}",
            "invalid arguments for edit: edits[0].old must be a string of at least 1 character(s)",
        },
        .{
            "bash",
            "{\"command\":\"true\",\"timeout\":1801,\"cwd\":\".\"}",
            "invalid arguments for bash: timeout must be an integer from 1 to 1800",
        },
    };
    for (calls) |call| {
        const result = dir.callJson(call[0], call[1]);
        try testing.expect(result.is_error);
        try testing.expectEqualStrings(call[2], result.text);
    }
}

test "read, write and edit accept paths relative to the working directory" {
    var dir: TestDir = try .init(testing.io);
    defer dir.deinit();
    const relative = try dir.relative("rel.txt");

    const wrote = dir.call("write", .{ .path = relative, .content = "abc" });
    try testing.expect(!wrote.is_error);

    const read_back = dir.call("read", .{ .path = relative });
    try testing.expect(!read_back.is_error);
    try testing.expect(std.mem.find(u8, read_back.text, "1│ abc") != null);

    const edits = &.{.{ .old = "a", .new = "A" }};
    const edited = dir.call("edit", .{ .path = relative, .edits = edits });
    try testing.expect(!edited.is_error);
    try testing.expectEqualStrings("Abc", try dir.read("rel.txt"));
}

test "read, write and edit refuse a path that the sandbox closes, also through a link" {
    var dir: TestDir = try .init(testing.io);
    defer dir.deinit();
    _ = try dir.write("open/a.txt", "abc");
    _ = try dir.write("closed/b.txt", "abc");
    _ = try dir.write("secret/c.txt", "abc");
    try dir.tmp.dir.symLink(testing.io, "../closed", "open/link", .{ .is_directory = true });
    try dir.tmp.dir.symLink(testing.io, "../closed/new.txt", "open/dangling", .{});

    var problems: std.ArrayList([]const u8) = .empty;
    const limits: sandbox.Sandbox = .{
        .cwd = dir.root,
        .policy = try sandbox.build(dir.arena(), testing.io, &.{.{
            .write = .{ .allow = &.{"open"} },
            .read = .{ .deny = &.{"secret"} },
        }}, .{ .cwd = dir.root }, &problems),
    };
    dir.sandbox = &limits;
    const edits = &.{.{ .old = "a", .new = "A" }};

    try testing.expect(
        !dir.call("write", .{ .path = try dir.path("open/new.txt"), .content = "x" }).is_error,
    );
    try testing.expect(
        !dir.call("edit", .{ .path = try dir.path("open/a.txt"), .edits = edits }).is_error,
    );
    try testing.expect(!dir.call("read", .{ .path = try dir.path("closed/b.txt") }).is_error);

    for ([_][]const u8{
        "closed/new.txt",
        "open/link/new.txt",
        "open/dangling",
        "open/../closed/new.txt",
    }) |sub| {
        const path = try dir.path(sub);
        const wrote = dir.call("write", .{ .path = path, .content = "x" });
        try testing.expect(wrote.is_error);
        try testing.expectEqualStrings(
            try dir.arena().print("{s}: the sandbox does not allow a write here", .{path}),
            wrote.text,
        );
    }
    try testing.expectError(
        error.FileNotFound,
        dir.tmp.dir.statFile(testing.io, "closed/new.txt", .{}),
    );

    const edited = dir.call("edit", .{ .path = try dir.path("open/link/b.txt"), .edits = edits });
    try testing.expect(edited.is_error);
    try testing.expectEqualStrings("abc", try dir.read("closed/b.txt"));
    // A file that edit cannot read is not edited, although its place is open to writes.
    const secret = try dir.path("secret/c.txt");
    try testing.expectEqualStrings(
        try dir.arena().print("{s}: the sandbox does not allow a read here", .{secret}),
        dir.call("edit", .{ .path = secret, .edits = edits }).text,
    );

    const refused = dir.call("read", .{ .path = secret });
    try testing.expect(refused.is_error);
    try testing.expectEqualStrings(
        try dir.arena().print("{s}: the sandbox does not allow a read here", .{secret}),
        refused.text,
    );
    try testing.expectEqualStrings(
        "1│ Abc\n",
        dir.call("read", .{ .path = try dir.path("open/a.txt") }).text,
    );
}

test "write and edit replace a file in one step and keep its permissions and a symlink to it" {
    const io = testing.io;
    var dir: TestDir = try .init(io);
    defer dir.deinit();
    _ = try dir.write("f.txt", "old");
    try dir.tmp.dir.setFilePermissions(io, "f.txt", .fromMode(0o751), .{});
    try dir.tmp.dir.symLink(io, "f.txt", "link.txt", .{});
    const link = try dir.path("link.txt");

    const edits = &.{.{ .old = "old", .new = "mid" }};
    const calls = [_][2][]const u8{ .{ "edit", "mid" }, .{ "write", "new" } };
    for (calls) |entry| {
        const before = try dir.tmp.dir.openFile(io, "f.txt", .{});
        defer before.close(io);
        var old: [8]u8 = undefined;
        const old_len = try before.readPositional(io, &.{&old}, 0);

        const result = if (std.mem.eql(u8, entry[0], "edit"))
            dir.call("edit", .{ .path = link, .edits = edits })
        else
            dir.call("write", .{ .path = link, .content = "new" });
        try testing.expect(!result.is_error);
        try testing.expectEqualStrings(entry[1], try dir.read("f.txt"));

        // A file opened before the call keeps the old contents only if the call replaced the file.
        var kept: [8]u8 = undefined;
        try testing.expectEqualStrings(
            old[0..old_len],
            kept[0..try before.readPositional(io, &.{&kept}, 0)],
        );
        var target: [64]u8 = undefined;
        try testing.expectEqualStrings(
            "f.txt",
            target[0..try dir.tmp.dir.readLink(io, "link.txt", &target)],
        );
        try testing.expectEqual(
            0o751,
            (try dir.tmp.dir.statFile(io, "f.txt", .{})).permissions.toMode() & 0o777,
        );
    }

    try dir.tmp.dir.symLink(io, "missing.txt", "dangling.txt", .{});
    try testing.expect(
        !dir.call("write", .{ .path = try dir.path("dangling.txt"), .content = "x" }).is_error,
    );
    try testing.expectEqualStrings("x", try dir.read("missing.txt"));
    try testing.expectEqual(
        .sym_link,
        (try dir.tmp.dir.statFile(io, "dangling.txt", .{ .follow_symlinks = false })).kind,
    );

    try dir.tmp.dir.symLink(io, "second.txt", "first.txt", .{});
    try dir.tmp.dir.symLink(io, "end.txt", "second.txt", .{});
    try testing.expect(
        !dir.call("write", .{ .path = try dir.path("first.txt"), .content = "y" }).is_error,
    );
    try testing.expectEqualStrings("y", try dir.read("end.txt"));
    try testing.expectEqual(
        .sym_link,
        (try dir.tmp.dir.statFile(io, "second.txt", .{ .follow_symlinks = false })).kind,
    );
}

test "write creates no directory that a later .. in the path cancels" {
    var dir: TestDir = try .init(testing.io);
    defer dir.deinit();
    try dir.tmp.dir.createDir(testing.io, "a", .default_dir);

    try testing.expect(
        dir.call("write", .{ .path = try dir.path("a/missing/../f.txt"), .content = "x" }).is_error,
    );
    try testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(testing.io, "a/missing", .{}));
    try testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(testing.io, "a/f.txt", .{}));
}

test "write makes no parent directory that the sandbox closes, also when it opens the file" {
    var dir: TestDir = try .init(testing.io);
    defer dir.deinit();
    try dir.tmp.dir.createDir(testing.io, "open", .default_dir);
    var problems: std.ArrayList([]const u8) = .empty;
    const limits: sandbox.Sandbox = .{
        .cwd = dir.root,
        .policy = try sandbox.build(dir.arena(), testing.io, &.{.{
            .write = .{ .allow = &.{ "open", "open/closed/f.txt" }, .deny = &.{"open/closed"} },
        }}, .{ .cwd = dir.root }, &problems),
    };
    dir.sandbox = &limits;

    const missing = try dir.path("open/closed");
    try testing.expectEqualStrings(
        try dir.arena().print("{s}: the sandbox does not allow a write here", .{missing}),
        dir.call("write", .{ .path = try dir.path("open/closed/f.txt"), .content = "x" }).text,
    );
    try testing.expectError(
        error.FileNotFound,
        dir.tmp.dir.statFile(testing.io, "open/closed", .{}),
    );
}

test "write and edit refuse a path or a link target that ends with a separator" {
    const io = testing.io;
    var dir: TestDir = try .init(io);
    defer dir.deinit();
    _ = try dir.write("f.txt", "old");
    try dir.tmp.dir.symLink(io, "f.txt/", "slash.txt", .{});
    const edits = &.{.{ .old = "old", .new = "new" }};

    const link = try dir.path("slash.txt");
    try testing.expect(dir.call("write", .{ .path = link, .content = "new" }).is_error);
    try testing.expect(dir.call("edit", .{ .path = link, .edits = edits }).is_error);
    try testing.expect(
        dir.call("edit", .{ .path = try dir.path("f.txt/"), .edits = edits }).is_error,
    );
    try testing.expectEqualStrings("old", try dir.read("f.txt"));
}

test "write and edit reject non-regular, read-only or hard-linked files unchanged" {
    const io = testing.io;
    var dir: TestDir = try .init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{
        .command = "mkfifo pipe",
        .timeout = @as(u32, 10),
        .cwd = dir.root,
    }).is_error);
    try dir.tmp.dir.symLink(io, "pipe", "pipe-link", .{});
    try dir.tmp.dir.createDir(io, "sub", .default_dir);
    _ = try dir.write("locked.txt", "old");
    try dir.tmp.dir.setFilePermissions(io, "locked.txt", .fromMode(0o444), .{});
    _ = try dir.write("linked.txt", "old");
    try dir.tmp.dir.hardLink("linked.txt", dir.tmp.dir, "other.txt", io, .{});

    const edits = &.{.{ .old = "old", .new = "new" }};
    const cases = [_][2][]const u8{
        .{ "pipe", "NotRegularFile" },
        .{ "pipe-link", "NotRegularFile" },
        .{ "sub", "IsDir" },
        .{ "locked.txt", "AccessDenied" },
        .{ "linked.txt", "MultipleLinks" },
    };
    for (cases) |case| {
        const path = try dir.path(case[0]);
        const expected = try dir.arena().print("{s}: {s}", .{ path, case[1] });
        try testing.expectEqualStrings(
            expected,
            dir.call("write", .{ .path = path, .content = "new" }).text,
        );
        try testing.expectEqualStrings(
            expected,
            dir.call("edit", .{ .path = path, .edits = edits }).text,
        );
    }

    try testing.expectEqual(
        .named_pipe,
        (try dir.tmp.dir.statFile(io, "pipe", .{ .follow_symlinks = false })).kind,
    );
    try testing.expectEqual(
        .sym_link,
        (try dir.tmp.dir.statFile(io, "pipe-link", .{ .follow_symlinks = false })).kind,
    );
    try testing.expectEqual(.directory, (try dir.tmp.dir.statFile(io, "sub", .{})).kind);
    try testing.expectEqualStrings("old", try dir.read("locked.txt"));
    try testing.expectEqual(
        0o444,
        (try dir.tmp.dir.statFile(io, "locked.txt", .{})).permissions.toMode() & 0o777,
    );
    try testing.expectEqualStrings("old", try dir.read("linked.txt"));
    try testing.expectEqualStrings("old", try dir.read("other.txt"));
    try testing.expectEqual(2, (try dir.tmp.dir.statFile(io, "linked.txt", .{})).nlink);
}

test "a call without a renderer or with bad arguments shows the raw arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry: Registry = try .builtin(arena);

    for ([_][2][]const u8{ .{ "grep", "{}" }, .{ "bash", "{bad" } }) |call| {
        const shown = (try registry.renderCall(arena, .{}, call[0], call[1])).?.summary;
        try testing.expectEqualStrings(call[1], try content.plain(arena, shown));
    }
}

test "skill call renders its name and read of SKILL.md renders as read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry: Registry = try .builtin(arena);

    const loaded = (try registry.renderCall(arena, .{ .cwd = "/work" }, "skill", "{\"name\":\"pdf\"}")).?;
    try testing.expectEqual(null, loaded.name);
    try testing.expectEqualStrings("pdf", try content.plain(arena, loaded.summary));

    const file = (try registry.renderCall(
        arena,
        .{ .cwd = "/work" },
        "read",
        "{\"path\":\"/work/.agents/skills/pdf/SKILL.md\"}",
    )).?;
    try testing.expectEqual(null, file.name);
    try testing.expectEqualStrings(".agents/skills/pdf/SKILL.md", try content.plain(arena, file.summary));
}

test "bash call renders command as bash code part and keeps cwd note muted outside it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry: Registry = try .builtin(arena);

    for ([_][]const u8{
        "{\"command\":\"ls\",\"cwd\":\"sub\"}",
        "{\"command\":\"ls\",\"cwd\":\"sub\",\"description\":\"List files\"}",
    }) |args| {
        const call = (try registry.renderCall(arena, .{ .cwd = "/work" }, "bash", args)).?;
        try testing.expectEqualStrings("ls  in sub", try content.plain(arena, call.summary));
        try testing.expectEqual(@as(usize, 2), call.body.len);
        try testing.expectEqualStrings("ls", call.body[0].bundle.get("text/x-shellscript").?.text);
        const note = call.body[1].bundle.segments().?;
        try testing.expectEqualStrings("in sub", note.text);
        try testing.expectEqual(content.Role.muted, note.runs[0].style.role);
    }
}

test "a failed call has no summary and shows the whole error expanded" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = fail(arena, "{s}", .{"first\nsecond"});
    try testing.expect(result.is_error);
    try testing.expectEqual(0, result.summary.len);
    try testing.expectEqualStrings("first\nsecond", result.body[0].bundle.plain().?);
}

test "each tool's call line sums up its arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry: Registry = try .builtin(arena);

    const calls = [_][3][]const u8{
        .{ "read", "{\"path\":\"a.txt\",\"offset\":2,\"limit\":3}", "a.txt  lines 2-4" },
        .{ "write", "{\"path\":\"a.txt\",\"content\":\"SECRET\"}", "a.txt" },
        .{ "edit", "{\"path\":\"a.txt\",\"edits\":[{\"old\":\"a\",\"new\":\"b\"}]}", "a.txt" },
        .{ "read", "{\"path\":\"/work/src/a.txt\"}", "src/a.txt" },
        .{ "read", "{\"path\":\"/workshop/b.txt\",\"offset\":10}", "/workshop/b.txt  from line 10" },
        .{ "read", "{\"path\":\"b.txt\",\"limit\":5}", "b.txt  lines 1-5" },
        .{ "write", "{\"path\":\"/work/a.txt\",\"content\":\"x\"}", "a.txt" },
        .{ "edit", "{\"path\":\"/work/a.txt\",\"edits\":[{\"old\":\"a\",\"new\":\"b\"}]}", "a.txt" },
        .{ "bash", "{\"command\":\"echo hi\",\"timeout\":10,\"cwd\":\".\"}", "echo hi" },
        .{ "bash", "{\"command\":\"echo hi\",\"timeout\":10,\"cwd\":\"/work\"}", "echo hi" },
        .{ "bash", "{\"command\":\"echo hi\",\"timeout\":10,\"cwd\":\"/work/\"}", "echo hi" },
        .{ "bash", "{\"command\":\"echo hi\",\"timeout\":10,\"cwd\":\"sub\"}", "echo hi  in sub" },
        .{ "bash", "{\"command\":\"echo hi\",\"timeout\":10,\"cwd\":\"/tmp\"}", "echo hi  in /tmp" },
    };
    for (calls) |call| {
        const shown = (try registry.renderCall(arena, .{ .cwd = "/work" }, call[0], call[1])).?.summary;
        try testing.expectEqualStrings(call[2], try content.plain(arena, shown));
        // Only the directory stands back from the command.
        if (shown.len > 1) {
            try testing.expectEqual(content.Role.muted, shown[1].style.role);
        }
    }
}

test {
    testing.refAllDecls(@This());
}

test "the file tools and bash resolve relative paths from the agent's cwd" {
    var dir: TestDir = try .init(testing.io);
    defer dir.deinit();
    _ = try dir.write("sub/keep.txt", "x");
    dir.metadata.cwd = dir.root;

    try testing.expect(!dir.call("write", .{ .path = "f.txt", .content = "hello world" }).is_error);
    try testing.expectEqualStrings("hello world", try dir.read("f.txt"));
    const edits = &.{.{ .old = "world", .new = "there" }};
    try testing.expect(!dir.call("edit", .{ .path = "f.txt", .edits = edits }).is_error);
    const shown = dir.call("read", .{ .path = "f.txt" });
    try testing.expect(!shown.is_error);
    try testing.expect(std.mem.find(u8, shown.text, "hello there") != null);

    const here = dir.call("bash", .{ .command = "pwd", .timeout = @as(u32, 10) });
    try testing.expectStringStartsWith(here.text, try dir.arena().print("{s}\n", .{dir.root}));
    const below = dir.call("bash", .{ .command = "pwd", .timeout = @as(u32, 10), .cwd = "sub" });
    const sub = try std.Io.Dir.path.join(dir.arena(), &.{ dir.root, "sub" });
    try testing.expectStringStartsWith(below.text, try dir.arena().print("{s}\n", .{sub}));
}

test "Context.resolve expands leading tilde from HOME" {
    var dir: TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    var env_map: std.process.Environ.Map = .init(arena);
    try env_map.put("HOME", dir.root);
    const block = try env_map.createPosixBlock(arena, .{});

    var ctx = dir.context();
    ctx.env.environ = .{ .block = block };
    ctx.env.metadata.cwd = "/other/work";

    try testing.expectEqualStrings(dir.root, try ctx.resolve(arena, "~"));
    const expected = try std.Io.Dir.path.join(arena, &.{ dir.root, "cfg/init.lua" });
    try testing.expectEqualStrings(expected, try ctx.resolve(arena, "~/cfg/init.lua"));
    // User-specific ~name is not expanded; it stays relative to cwd.
    try testing.expectEqualStrings("/other/work/~other/file", try ctx.resolve(arena, "~other/file"));

    // Empty HOME falls back to cwd resolution.
    var empty_map: std.process.Environ.Map = .init(arena);
    try empty_map.put("HOME", "");
    ctx.env.environ = .{ .block = try empty_map.createPosixBlock(arena, .{}) };
    try testing.expectEqualStrings("/other/work/~/cfg", try ctx.resolve(arena, "~/cfg"));
}

test "Builtin projects Env, Detail, Runtime, and Turn capabilities" {
    const EmptyArgs = struct {};
    const TextOut = struct { text: []const u8 };
    const noopRender = struct {
        fn call(_: Allocator, _: RenderContext, _: EmptyArgs) Allocator.Error!RenderedCall {
            return .{ .summary = &.{} };
        }
        fn result(_: Allocator, _: []const u8, _: struct {}) Allocator.Error!RenderedResult {
            return .{};
        }
    };

    const EnvDetailMod = struct {
        pub const definition = .{
            .name = "env_only",
            .description = "Uses Env and Detail.",
            .Args = EmptyArgs,
            .execute = execute,
        };
        pub const renderCall = noopRender.call;
        pub const renderResult = noopRender.result;
        fn execute(env: Env, detail: Detail, arena: Allocator, _: EmptyArgs) !TextOut {
            if (env.metadata.cwd == null) {
                detail.set("missing cwd");
                return error.MissingCwd;
            }
            return .{ .text = try arena.print("{s}", .{env.metadata.cwd.?}) };
        }
    };

    const TurnMod = struct {
        pub const definition = .{
            .name = "fg_only",
            .description = "Requires foreground Turn.",
            .background = false,
            .Args = EmptyArgs,
            .execute = execute,
        };
        pub const renderCall = noopRender.call;
        pub const renderResult = noopRender.result;
        fn execute(turn: Turn, _: Allocator, _: EmptyArgs) !TextOut {
            return .{ .text = if (turn.cd != null) "has-cd" else "no-cd" };
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var abort: Latch = .{};

    const env_tool = &Builtin(EnvDetailMod).tool;
    const base_ctx: Context = .{
        .env = .{ .io = testing.io, .environ = .empty, .metadata = .{ .cwd = "/work" } },
        .call = .{ .abort = &abort },
    };
    const ok = env_tool.execute(env_tool, base_ctx, arena, "{}");
    try testing.expect(!ok.is_error);
    try testing.expectEqualStrings("/work", ok.text);

    var no_cwd = base_ctx;
    no_cwd.env.metadata.cwd = null;
    const err_res = env_tool.execute(env_tool, no_cwd, arena, "{}");
    try testing.expect(err_res.is_error);
    try testing.expectEqualStrings("missing cwd", err_res.text);

    const turn_tool = &Builtin(TurnMod).tool;
    const missing_turn = turn_tool.execute(turn_tool, base_ctx, arena, "{}");
    try testing.expect(missing_turn.is_error);
    try testing.expectEqualStrings("fg_only is not available here", missing_turn.text);

    var with_turn = base_ctx;
    with_turn.turn = .{};
    const has_turn = turn_tool.execute(turn_tool, with_turn, arena, "{}");
    try testing.expect(!has_turn.is_error);
    try testing.expectEqualStrings("no-cd", has_turn.text);
}

test "Builtin rejects missing required Runtime and permits optional capabilities" {
    const EmptyArgs = struct {};
    const TextOut = struct { text: []const u8 };
    const noopRender = struct {
        fn call(_: Allocator, _: RenderContext, _: EmptyArgs) Allocator.Error!RenderedCall {
            return .{ .summary = &.{} };
        }
        fn result(_: Allocator, _: []const u8, _: struct {}) Allocator.Error!RenderedResult {
            return .{};
        }
    };

    const RuntimeMod = struct {
        pub const definition = .{
            .name = "need_rt",
            .description = "Requires Runtime.",
            .Args = EmptyArgs,
            .execute = execute,
        };
        pub const renderCall = noopRender.call;
        pub const renderResult = noopRender.result;
        fn execute(rt: Runtime, _: Allocator, _: EmptyArgs) !TextOut {
            return .{ .text = rt.agent_id };
        }
    };

    const OptionalMod = struct {
        pub const definition = .{
            .name = "opt_caps",
            .description = "Accepts optional Runtime and Turn.",
            .background = true,
            .Args = EmptyArgs,
            .execute = execute,
        };
        pub const renderCall = noopRender.call;
        pub const renderResult = noopRender.result;
        fn execute(rt: ?Runtime, turn: ?Turn, arena: Allocator, _: EmptyArgs) !TextOut {
            return .{ .text = try arena.print("{any}:{any}", .{ rt != null, turn != null }) };
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var abort: Latch = .{};

    const rt_tool = &Builtin(RuntimeMod).tool;
    const bare_ctx: Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
    };
    const missing_rt = rt_tool.execute(rt_tool, bare_ctx, arena, "{}");
    try testing.expect(missing_rt.is_error);
    try testing.expectEqualStrings("need_rt is not available here", missing_rt.text);

    var with_rt = bare_ctx;
    with_rt.runtime = .{ .agent_id = "agent-7" };
    const got_rt = rt_tool.execute(rt_tool, with_rt, arena, "{}");
    try testing.expect(!got_rt.is_error);
    try testing.expectEqualStrings("agent-7", got_rt.text);

    const opt_tool = &Builtin(OptionalMod).tool;
    const none = opt_tool.execute(opt_tool, bare_ctx, arena, "{}");
    try testing.expect(!none.is_error);
    try testing.expectEqualStrings("false:false", none.text);

    var both = with_rt;
    both.turn = .{};
    const some = opt_tool.execute(opt_tool, both, arena, "{}");
    try testing.expect(!some.is_error);
    try testing.expectEqualStrings("true:true", some.text);
}

const Counter = struct {
    const State = struct { n: u32 };

    fn execute(_: *const Tool, _: Context, arena: Allocator, _: []const u8) Result {
        return continueWith(arena, State{ .n = 1 });
    }

    fn step(
        target_tool: *const Tool,
        ctx: Context,
        arena: Allocator,
        step_args: []const u8,
        saved: ?[]const u8,
    ) Result {
        const state_json = saved orelse return execute(target_tool, ctx, arena, step_args);
        if (ctx.turn != null) return fail(arena, "a continue step received the turn", .{});
        const state = std.json.parseFromSliceLeaky(State, arena, state_json, .{}) catch
            return fail(arena, "invalid state: {s}", .{state_json});
        if (state.n == 3) return .{ .text = "counted 3" };
        return continueWith(arena, State{ .n = state.n + 1 });
    }

    const tool: Tool = .{
        .name = "counter",
        .description = "Counts to 3 in steps.",
        .parameters_json = "{}",
        .advance = step,
    };
};

test "a step distinguishes an absent value from every JSON result and a false state" {
    const Probe = struct {
        fn step(_: *const Tool, _: Context, _: Allocator, args: []const u8, _: ?[]const u8) Result {
            if (args.len == 0) return .{ .text = "", .has_result = false, .next = "false" };
            return .{ .text = "", .details_json = args, .next = "false" };
        }
    };
    const fixture: Tool = .{
        .name = "value",
        .description = "",
        .parameters_json = "{}",
        .advance = Probe.step,
    };
    var abort: Latch = .{};
    const ctx: Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
    };
    const absent = fixture.evaluate(ctx, testing.allocator, "", null);
    try testing.expect(!absent.has_result);
    try testing.expectEqualStrings("false", absent.next.?);
    for ([_][]const u8{ "false", "0", "\"\"", "null", "[]", "{}", "{\"job\":18}" }) |value| {
        const offered = fixture.evaluate(ctx, testing.allocator, value, null);
        try testing.expect(offered.has_result);
        try testing.expectEqualStrings(value, offered.details_json);
        try testing.expectEqualStrings("false", offered.next.?);
    }
}

test "the final text reply replaces initial metadata" {
    const Fixture = struct {
        fn begin(_: *const Tool, _: Context, _: Allocator, _: []const u8) Result {
            return .{ .text = "launch", .details_json = "{\"job\":\"domain\"}", .next = "false" };
        }

        fn finish(
            target: *const Tool,
            ctx: Context,
            arena: Allocator,
            args: []const u8,
            saved: ?[]const u8,
        ) Result {
            const state = saved orelse return begin(target, ctx, arena, args);
            return plainResult(arena, state, false);
        }
    };
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    var abort: Latch = .{};
    const ctx: Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
    };
    var tool = Counter.tool;
    tool.advance = Fixture.finish;
    const reply = tool.run(ctx, storage.allocator(), "{}");
    try testing.expect(reply.has_result);
    try testing.expectEqualStrings("false", reply.text);
    try testing.expectEqualStrings("", reply.details_json);
}

test "a call runs its continue stages without the turn until a stage returns a result" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var abort: Latch = .{};
    const ctx: Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
        .turn = .{},
    };
    const result = Counter.tool.run(ctx, arena_state.allocator(), "{}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("counted 3", result.text);
    try testing.expectEqual(null, result.next);
}

test "a resumed call runs its continue stage from the saved state" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var abort: Latch = .{};
    const ctx: Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
    };
    const result = Counter.tool.resumeFrom(ctx, arena_state.allocator(), "{}", "{\"n\":3}");
    try testing.expectEqualStrings("counted 3", result.text);
}

test "a continuation from a tool without a continue stage fails the call" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var abort: Latch = .{};
    const ctx: Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
    };
    var tool = Counter.tool;
    tool.advance = null;
    tool.execute = Counter.execute;
    const result = tool.run(ctx, arena_state.allocator(), "{}");
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("counter has no continue stage", result.text);
}

test "the step loop stops between steps when abort is set" {
    const Aborting = struct {
        const Self = @This();
        abort: *Latch,
        io: std.Io,
        steps_ran: u32 = 0,

        fn execute(_: *const Tool, _: Context, arena: Allocator, _: []const u8) Result {
            return continueWith(arena, .{ .n = @as(u32, 1) });
        }

        fn step(
            self_tool: *const Tool,
            context: Context,
            arena: Allocator,
            step_args: []const u8,
            saved: ?[]const u8,
        ) Result {
            if (saved == null) return execute(self_tool, context, arena, step_args);
            const self: *Self = @ptrCast(@alignCast(self_tool.ctx.?));
            self.steps_ran += 1;
            self.abort.set(self.io);
            if (self.steps_ran >= 5) return plainResult(arena, "did not abort", false);
            return continueWith(arena, .{ .n = self.steps_ran + 1 });
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var abort: Latch = .{};
    var state: Aborting = .{ .abort = &abort, .io = testing.io };
    const tool: Tool = .{
        .name = "aborting",
        .description = "Aborts after first stage.",
        .parameters_json = "{}",
        .ctx = &state,
        .advance = Aborting.step,
    };
    const ctx: Context = .{
        .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty },
        .call = .{ .abort = &abort },
    };
    const result = tool.run(ctx, arena_state.allocator(), "{}");
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("interrupted", result.text);
    try testing.expectEqual(1, state.steps_ran);
}

test "the advance loop bounds memory across many continue stages" {
    const CountingAllocator = @import("../base/CountingAllocator.zig");
    const Churned = struct {
        fn execute(_: *const Tool, _: Context, arena: Allocator, _: []const u8) Result {
            return continueWith(arena, .{ .n = @as(u32, 0) });
        }

        fn step(
            target_tool: *const Tool,
            context: Context,
            arena: Allocator,
            step_args: []const u8,
            saved: ?[]const u8,
        ) Result {
            const state_json = saved orelse return execute(target_tool, context, arena, step_args);
            const parsed = std.json.parseFromSliceLeaky(struct { n: u32 }, arena, state_json, .{}) catch unreachable;
            const scratch = arena.alloc(u8, 4096) catch unreachable;
            @memset(scratch, 'x');
            if (parsed.n < 200) return continueWith(arena, .{ .n = parsed.n + 1 });
            return plainResult(arena, "done", false);
        }
    };

    var counted: CountingAllocator = .init(testing.allocator);
    var arena_state: std.heap.ArenaAllocator = .init(counted.allocator());
    defer arena_state.deinit();
    var abort: Latch = .{};
    const tool: Tool = .{
        .name = "churned",
        .description = "Allocates scratch memory each stage.",
        .parameters_json = "{}",
        .advance = Churned.step,
    };
    const ctx: Context = .{
        .env = .{ .io = testing.io, .gpa = counted.allocator(), .environ = .empty },
        .call = .{ .abort = &abort },
    };
    const result = tool.run(ctx, arena_state.allocator(), "{}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("done", result.text);
    try testing.expect(counted.counts().peak < 128 * 1024);
}

test "the step loop rejects oversized continue state" {
    const Huge = struct {
        fn execute(_: *const Tool, _: Context, arena: Allocator, _: []const u8) Result {
            const big = arena.alloc(u8, 256 * 1024 + 1) catch unreachable;
            @memset(big, 'a');
            return .{ .text = "", .next = big };
        }

        fn step(
            target_tool: *const Tool,
            context: Context,
            arena: Allocator,
            step_args: []const u8,
            saved: ?[]const u8,
        ) Result {
            if (saved == null) return execute(target_tool, context, arena, step_args);
            return plainResult(arena, "should not run", false);
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var abort: Latch = .{};
    const tool: Tool = .{
        .name = "huge",
        .description = "Emits oversized continue state.",
        .parameters_json = "{}",
        .advance = Huge.step,
    };
    const ctx: Context = .{
        .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty },
        .call = .{ .abort = &abort },
    };
    const result = tool.run(ctx, arena_state.allocator(), "{}");
    try testing.expect(result.is_error);
    try testing.expect(std.mem.find(u8, result.text, "continue state exceeds") != null);
}

test "the step loop forwards ctx.call.nested across steps" {
    const Recorder = struct {
        const Self = @This();
        ids: [3][]const u8 = undefined,
        count: usize = 0,

        fn onCall(_: *anyopaque, _: CallEvent) void {}
        fn onStart(_: *anyopaque, _: []const u8, _: i64, _: []const Action) void {}
        fn onResult(raw: *anyopaque, result: ResultEvent) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.ids[self.count] = result.call_id;
            self.count += 1;
        }
    };
    const NestedStepper = struct {
        fn emit(ctx: Context, id: []const u8) void {
            const nested = ctx.call.nested.?;
            nested.on_result(nested.ctx, .{ .call_id = id, .parent_call_id = "p" });
        }

        fn execute(_: *const Tool, ctx: Context, arena: Allocator, _: []const u8) Result {
            emit(ctx, "n0");
            return continueWith(arena, .{ .n = @as(u32, 1) });
        }

        fn step(
            target_tool: *const Tool,
            ctx: Context,
            arena: Allocator,
            step_args: []const u8,
            saved: ?[]const u8,
        ) Result {
            const state_json = saved orelse return execute(target_tool, ctx, arena, step_args);
            const parsed = std.json.parseFromSliceLeaky(struct { n: u32 }, arena, state_json, .{}) catch unreachable;
            if (parsed.n == 1) {
                emit(ctx, "n1");
                return continueWith(arena, .{ .n = @as(u32, 2) });
            }
            emit(ctx, "n2");
            return plainResult(arena, "ok", false);
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var abort: Latch = .{};
    var rec: Recorder = .{};
    const tool: Tool = .{
        .name = "nested_stepper",
        .description = "Reports nested calls on each stage.",
        .parameters_json = "{}",
        .advance = NestedStepper.step,
    };
    const ctx: Context = .{
        .env = .{ .io = testing.io, .gpa = testing.allocator, .environ = .empty },
        .call = .{
            .abort = &abort,
            .nested = .{
                .ctx = &rec,
                .on_call = Recorder.onCall,
                .on_start = Recorder.onStart,
                .on_result = Recorder.onResult,
            },
        },
    };
    const result = tool.run(ctx, arena_state.allocator(), "{}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("ok", result.text);
    try testing.expectEqual(@as(usize, 3), rec.count);
    try testing.expectEqualStrings("n0", rec.ids[0]);
    try testing.expectEqualStrings("n1", rec.ids[1]);
    try testing.expectEqualStrings("n2", rec.ids[2]);
}

test "Tool.drive fails cleanly when a foreground tool exceeds max_foreground_stages" {
    const Runaway = struct {
        fn step(_: *const Tool, _: Context, arena: Allocator, _: []const u8, _: ?[]const u8) Result {
            return continueWith(arena, 1);
        }
    };
    const tool: Tool = .{
        .name = "runaway",
        .description = "",
        .parameters_json = "{}",
        .advance = Runaway.step,
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var abort: Latch = .{};
    const ctx: Context = .{
        .env = .{ .io = testing.io, .environ = .empty, .gpa = testing.allocator },
        .call = .{ .abort = &abort },
    };
    const result = tool.run(ctx, arena_state.allocator(), "{}");
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("tool exceeded maximum continue steps", result.text);
}

test "Result.journalDetails preserves non-empty details_json and omits empty objects" {
    const with_data: Result = .{ .text = "ok", .details_json = "{\"job\":7}" };
    try testing.expectEqualStrings("{\"job\":7}", with_data.journalDetails());
    const empty_obj: Result = .{ .text = "ok", .details_json = "{}" };
    try testing.expectEqualStrings("", empty_obj.journalDetails());
    const missing: Result = .{ .text = "ok" };
    try testing.expectEqualStrings("", missing.journalDetails());
}
