const std = @import("std");
const builtin = @import("builtin");

const vaxis = @import("vaxis");

const attach = @import("app/attach.zig");
const noSigpipe = @import("app/child.zig").noSigpipe;
const commands = @import("app/commands.zig");
const flags = @import("app/flags.zig");
const serve = @import("app/serve.zig");
const session_cmd = @import("app/session_cmd.zig");
const handover = @import("base/handover.zig");
const logging = @import("base/log.zig");
const paths = @import("base/paths.zig");
const trace = @import("base/trace.zig");
const workaround = @import("base/workaround.zig");
const compaction = @import("core/compaction.zig");
const Core = @import("core/core.zig").Core;
const extension = @import("lua/extension.zig");
const http_client = @import("net/http.zig");
const tls = @import("net/tls.zig");
const agents = @import("prompt/agents.zig");
const context = @import("prompt/context.zig");
const docs = @import("prompt/docs.zig");
const FileCache = @import("prompt/FileCache.zig");
const system_prompt = @import("prompt/prompt.zig");
const resources = @import("prompt/resources.zig");
const skills = @import("prompt/skills.zig");
const protocol = @import("protocol/protocol.zig");
const auth = @import("providers/auth.zig");
const config = @import("providers/config.zig");
const fake_provider = @import("providers/fake.zig");
const http_provider = @import("providers/http.zig");
const models = @import("providers/models.zig");
const runtime = @import("runtime/runtime.zig");
const sandbox = @import("sandbox/sandbox.zig");
const shims = @import("sandbox/shims.zig");
const session_dirs = @import("session/dirs.zig");
const Journal = @import("session/Journal.zig");
const test_support = @import("testing.zig");
const mcp = @import("tools/mcp.zig");
const Registry = @import("tools/registry.zig").Registry;
const tools = @import("tools/tools.zig");
const web = @import("web/web.zig");

pub const std_options: std.Options = .{
    .log_level = .debug,
    .log_scope_levels = &.{
        .{ .scope = .vaxis, .level = .err },
        .{ .scope = .vaxis_parser, .level = .err },
        .{ .scope = .vaxis_terminal, .level = .err },
    },
    .logFn = logging.write,
};

/// Restores the terminal before the default panic output when the program panics.
pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(message: []const u8, ret_addr: ?usize) noreturn {
    vaxis.recover();
    std.debug.defaultPanic(message, ret_addr);
}

/// Opens the log of the session `id` in the directory `dir`, and creates both
/// if needed.
fn openLog(arena: std.mem.Allocator, io: std.Io, dir: []const u8, id: []const u8) !std.Io.File {
    const cwd: std.Io.Dir = .cwd();
    _ = try cwd.createDirPathStatus(io, dir, .fromMode(0o700));
    const path = try logging.sessionPath(arena, dir, id);
    const file = try cwd.createFile(io, path, .{ .truncate = false, .permissions = .fromMode(0o600) });
    logging.enableAppend(file.handle);
    return file;
}

/// Sends the standard error of this process, panics too, to `file`, and closes
/// `file`.
fn logTo(io: std.Io, file: std.Io.File) !void {
    defer if (file.handle != std.posix.STDERR_FILENO) file.close(io);
    comptime workaround.recheckAfter("0.17.1", "std.Io cannot replace a standard stream");
    while (true) {
        switch (std.posix.errno(std.posix.system.dup2(file.handle, std.posix.STDERR_FILENO))) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.Unexpected,
        }
    }
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    logging.writeFileOnly(.err, .default, format, args);
    std.debug.print(format ++ "\n", args);
    std.process.exit(1);
}

/// Exits with the errors of the configuration when there are any.
fn failOnErrors(arena: std.mem.Allocator, host: *const extension.Host) !void {
    var errors: std.ArrayList([]const u8) = .empty;
    for (host.notices.items) |notice| if (notice.level == .err and !notice.sent) {
        try errors.append(arena, notice.text);
    };
    if (errors.items.len > 0) fail("{s}", .{try std.mem.join(arena, "\n", errors.items)});
}

pub fn main(start: std.process.Init) !void {
    var init = start;
    const gpa = init.gpa;
    const io = init.io;

    var stderr_buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);

    // A shim runs outside the sandbox, so it does the least it can, before
    // jig reads anything else.
    var image_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (shims.imagePath(&image_buffer)) |image| if (shims.isShim(io, image)) {
        const shim_arena = init.arena.allocator();
        const shim_argv = try init.minimal.args.toSlice(shim_arena);
        const shim_args = try shim_arena.alloc([]const u8, shim_argv.len -| 1);
        for (shim_args, shim_argv[1..]) |*arg, given| arg.* = given;
        std.process.exit(shims.run(shim_arena, io, image, shim_args, init.environ_map, &stderr.interface));
    };

    trace.init();

    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_length = try std.process.currentPath(io, &cwd_buffer);
    const cwd = cwd_buffer[0..cwd_length];

    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const args = try arena.alloc([]const u8, argv.len);
    for (args, argv) |*arg, given| arg.* = given;
    const taken = handover.take(arena, io, &init.minimal.environ, init.environ_map) catch |err|
        fail("cannot restart: {t}", .{err});
    if (args.len > 1 and std.mem.eql(u8, args[1], "auth")) {
        const settings = try serve.loadSettings(gpa, arena, io, init.environ_map, cwd, &stderr.interface);
        std.process.exit(
            try commands.authCommand(
                init.gpa,
                arena,
                io,
                init.environ_map,
                settings,
                args[2..],
            ),
        );
    }
    if (args.len > 1 and (std.mem.eql(u8, args[1], "web") or std.mem.eql(u8, args[1], "docs"))) {
        logging.configureProcess(arena, io, init.environ_map, .{ .role = "web" });
        var exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const exe = exe_buffer[0..try std.process.executablePath(io, &exe_buffer)];
        const docs_dir = try docs.dir(arena, io, exe);
        const code = if (std.mem.eql(u8, args[1], "web"))
            try web.command(gpa, arena, io, init.environ_map, args, taken, docs_dir)
        else
            try web.docsCommand(gpa, arena, io, init.environ_map, args, taken, docs_dir);
        if (code != 0) std.process.exit(code);
        return;
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], "session")) {
        std.process.exit(try session_cmd.command(gpa, arena, io, init.environ_map, cwd, args[2..]));
    }
    if (std.mem.eql(u8, std.Io.Dir.path.basename(args[0]), sandbox.launcher_name)) {
        var detail: []const u8 = "";
        const failure = sandbox.launch(arena, io, args[1..], &detail);
        switch (failure.stage) {
            .sandbox => std.debug.print(
                "jig: cannot apply the sandbox: {s}{s}{t}\n",
                .{ detail, if (detail.len == 0) "" else ": ", failure.err },
            ),
            .start => std.debug.print("jig: cannot start {s}: {t}\n", .{ args[1], failure.err }),
        }
        std.process.exit(126);
    }
    const attaches = args.len > 1 and std.mem.eql(u8, args[1], "attach");
    const attaching: ?flags.Attach = if (attaches) flags.attachArgs(arena, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingAddress => fail("jig attach needs a SESSION, unix://PATH, or fd://N", .{}),
        error.UnknownAddress => fail("jig attach requires a session ID, unix://PATH, or fd://N with N >= 3", .{}),
    } else null;
    const serves = args.len > 1 and std.mem.eql(u8, args[1], "serve");
    if (serves) runtime.startSession();
    const own_args = if (serves) try std.mem.concat(arena, []const u8, &.{ args[0..1], args[2..] }) else args;
    var unknown: []const u8 = undefined;
    const parsed = flags.parseFlagsNaming(
        if (attaching) |found| found.args else own_args,
        if (serves) .serve else .ui,
        &unknown,
    ) catch |err| switch (err) {
        error.UnknownArgument => fail("unknown argument: {s} (see jig --help)", .{unknown}),
        else => fail("{s}", .{flags.explain(err)}),
    };
    if (parsed.help) {
        var out = std.Io.File.stdout().writerStreaming(io, &.{});
        try out.interface.writeAll(flags.usage);
        std.process.exit(0);
    }

    var adopted: ?attach.Adopted = null;
    var attach_session: ?attach.AttachSession = null;
    if (attaching) |found| switch (found.address) {
        .fd, .unix => {
            adopted = .{
                .connection = found.connect(io) catch |err| switch (err) {
                    error.BadFileDescriptor => fail("jig attach: {s} is not open", .{args[2]}),
                    else => fail("jig attach: cannot connect to {s}: {t}", .{ args[2], err }),
                },
                .socket = if (found.address == .unix) found.address.unix else null,
            };
        },
        .session => |sid| {
            if (try attach.liveCore(arena, io, init.environ_map, .{ .id = sid })) |live| {
                adopted = live;
            } else {
                const sessions_root: ?[]const u8 = session_dirs.root(arena, init.environ_map) catch null;
                const found_cwd: ?[]const u8 = if (sessions_root) |root|
                    try session_dirs.findSessionCwd(arena, io, root, sid)
                else
                    null;
                const session_cwd = found_cwd orelse fail("jig attach: session {s} not found", .{sid});
                var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const current_cwd: ?[]const u8 = if (std.Io.Dir.cwd().realPath(io, &cwd_buf)) |len|
                    cwd_buf[0..len]
                else |_|
                    null;
                const resolved = try session_dirs.resolveResumeCwd(
                    arena,
                    io,
                    sessions_root,
                    sid,
                    session_cwd,
                    current_cwd,
                );
                attach_session = .{ .id = sid, .cwd = resolved orelse "" };
            }
        },
    };

    if (!serves) {
        const ui_args = if (attaching) |found| found.args else args;
        const ended = try attach.runUi(init, taken, ui_args, parsed, adopted, attach_session);

        if (ended.session_id.len > 0) {
            const stdout: std.Io.File = .stdout();
            var out_buffer: [256]u8 = undefined;
            var out = stdout.writerStreaming(io, &out_buffer);
            const term: std.Io.Terminal = .{
                .writer = &out.interface,
                .mode = attach.terminalMode(io, stdout, init.environ_map),
            };
            // ziglint-ignore: Z026
            attach.writeResumeHint(term, ended.session_id) catch {};
            // ziglint-ignore: Z026
            out.interface.flush() catch {};
        }

        if (ended.failure) |failure| {
            fail("{s}", .{failure});
        }

        return;
    }
    noSigpipe(std.posix.STDOUT_FILENO);
    logging.configureProcess(arena, io, init.environ_map, .{
        .role = "core",
        .has_log_file = parsed.log_dir != null,
    });

    const config_dir: ?[]const u8 = paths.configDir(arena, init.environ_map) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => null,
    };
    const init_path: ?[]const u8 = if (config_dir != null and !parsed.no_init) try std.Io.Dir.path.join(
        arena,
        &.{ config_dir.?, "init.lua" },
    ) else null;
    const init_source: ?[]const u8 = if (init_path) |path| std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(16 * 1024 * 1024),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => null,
        else => fail("cannot read {s}: {t}", .{ path, err }),
    } else null;

    const lua_path: ?[]const u8 = if (parsed.lua) |path|
        try std.Io.Dir.path.resolve(arena, &.{ cwd, path })
    else
        null;
    if (lua_path != null and config_dir == null) fail("--lua needs a home directory", .{});

    var exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe = exe_buffer[0..try std.process.executablePath(io, &exe_buffer)];
    const fingerprint = serve.BinaryFingerprint.capture(io, exe) catch null;
    if (runtime.runtimeParent(arena, io, init.environ_map)) |parent| {
        runtime.removeOwned(gpa, io, parent);
    } else |_| {}

    const docs_dir = try docs.dir(arena, io, exe);
    // The settings on `jig` before `init.lua` changes them, and all there is without one.
    const defaults: extension.Host.Settings = .{
        .resources = .{
            .context = &context.default_names,
            .skills = try skills.defaults(arena, init.environ_map, config_dir),
        },
        .providers = config.builtin_providers,
        .auth = &auth.default_sources,
        .limits = .{ .idle = if (parsed.session == .none) null else agents.Limits.saved_idle },
    };
    var settings = defaults;

    // The VM starts only for a user who has an `init.lua`.
    var builder: Registry.Builder = try .init(arena);
    var agent_kinds: tools.agent.Agents = .{};
    try builder.register(tools.agent.spawn_tool);
    try builder.register(tools.agent.message_tool);
    try builder.register(tools.agent.interrupt_tool);
    var host: ?*extension.Host = null;
    defer if (host) |lua_host| lua_host.destroy();
    if (init_source != null or lua_path != null) {
        const lua_host = try serve.bootstrapHost(
            gpa,
            arena,
            io,
            init.environ_map,
            cwd,
            config_dir.?,
            exe,
            docs_dir,
            &builder,
            defaults,
            init_source,
            lua_path,
        );
        host = lua_host;
        settings = try lua_host.finishInit(arena, defaults);
        if (lua_path != null and taken.state.len == 0) try failOnErrors(arena, lua_host);
    }
    var registry = builder.registry();
    if (host) |lua_host| lua_host.tool_registry = &registry;
    defer if (host) |lua_host| {
        lua_host.tool_registry = null;
    };

    const known = try serve.credentialsFor(arena, io, init.environ_map, settings.auth);
    var problems: std.ArrayList(Core.Problem) = .empty;
    var events: std.ArrayList(protocol.Notice) = .empty;
    var catalog_notices: std.ArrayList(protocol.Notice) = .empty;
    var roots: tls.Roots = .{ .ssl_cert_file = init.environ_map.get("SSL_CERT_FILE") };
    defer roots.deinit(gpa);
    const proxies: http_client.Proxies = try .fromEnviron(arena, init.environ_map);
    var catalogs: serve.Catalogs = undefined;
    try catalogs.init(gpa, arena, io, init.environ_map, host, &settings, known.credentials, &catalog_notices);
    for (catalog_notices.items) |notice| {
        try problems.append(arena, .{ .source = .catalogs, .kind = notice.kind, .text = notice.text() });
    }
    defer catalogs.deinit();
    var loaded = try config.build(arena, .{
        .providers = catalogs.merged,
        .credentials = known.credentials,
    }, init.environ_map);
    catalogs.loaded = &loaded;
    catalogs.roots = &roots;
    catalogs.proxies = proxies;
    if (known.notice) |text| try problems.append(arena, .{ .source = .credentials, .text = text });
    if (host) |lua_host| for (lua_host.notices.items) |notice| switch (notice.level) {
        .info => try events.append(arena, try protocol.Notice.initPlain(arena, .info, notice.text)),
        .warning => try problems.append(arena, .{ .source = .init, .kind = .warning, .text = notice.text }),
        .err => try problems.append(arena, .{ .source = .init, .text = notice.text }),
    };
    for (loaded.notices) |text| try problems.append(arena, .{ .source = .config, .text = text });

    const journal = try gpa.create(Journal);
    var earlier: ?Journal.Loaded = null;
    defer if (earlier) |loaded_session| loaded_session.deinit(gpa);
    var new_id: [Journal.id_len]u8 = undefined;
    var session_id: []const u8 = "";
    var session_dir: ?std.Io.Dir = null;
    defer if (session_dir) |dir| dir.close(io);
    const sessions_root: ?[]const u8 = session_dirs.root(arena, init.environ_map) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => if (parsed.session != .none) fail(
            "cannot find the directory for sessions: {t}",
            .{err},
        ) else null,
    };
    var moved_from: ?[]const u8 = null;
    if (parsed.session != .none) {
        const root = sessions_root.?;
        const dir = session_dirs.openDir(
            io,
            root,
            cwd,
        ) catch |err| fail("cannot open the directory for sessions below {s}: {t}", .{ root, err });
        session_dir = dir;
        const wanted: ?[]const u8 = switch (parsed.session) {
            .none => unreachable,
            .new => null,
            .id => |id| id,
            .last_used => id: {
                const last = session_dirs.lastUsed(
                    gpa,
                    io,
                    dir,
                ) catch |err| fail("cannot read the sessions of this directory: {t}", .{err});
                new_id = last orelse fail("this directory has no session to continue", .{});
                break :id &new_id;
            },
        };
        if (wanted) |id| {
            var damage: Journal.Damage = .{};
            var opened = journal.open(gpa, io, dir, id, &damage);
            if (opened == error.FileNotFound) {
                const moved = session_dirs.moveSession(arena, io, root, id, dir) catch |err| switch (err) {
                    error.WouldBlock => fail("session {s} is already in use", .{id}),
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                if (moved) |from_cwd| {
                    moved_from = from_cwd;
                    opened = journal.open(gpa, io, dir, id, &damage);
                }
            }
            earlier = opened catch |err| switch (err) {
                error.WouldBlock => fail("session {s} is already in use", .{id}),
                error.Invalid, error.UnsupportedVersion => {
                    const name = try arena.print("{s}{s}", .{ id, Journal.extension });
                    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    const path = if (dir.realPath(
                        io,
                        &path_buffer,
                    )) |len| try std.Io.Dir.path.join(arena, &.{ path_buffer[0..len], name }) else |_| name;
                    fail("cannot continue session {s}: line {d} of {s} is {s}; jig did not change the file", .{
                        id,
                        damage.line,
                        path,
                        if (err == error.Invalid) "not valid" else "from a newer jig",
                    });
                },
                else => fail("cannot continue session {s}: {t}", .{ id, err }),
            };
            session_id = try arena.dupe(u8, id);
        } else {
            new_id = Journal.newId(io);
            journal.createDeferred(gpa, io, dir, &new_id, cwd) catch |err| fail(
                "cannot start a session file: {t}",
                .{err},
            );
            session_id = &new_id;
        }
    }
    if (parsed.session == .none) {
        new_id = Journal.newId(io);
        session_id = &new_id;
        journal.createMemory(gpa, io, cwd) catch fail("cannot start the session in memory", .{});
    }
    logging.setContext(io, "core", session_id);
    logging.writeFileOnly(.info, .core, "start cwd={s}", .{cwd});
    const session_log: ?std.Io.File = if (parsed.log_dir) |path|
        openLog(arena, io, path, session_id) catch |err| fail("cannot write a log to {s}: {t}", .{ path, err })
    else
        null;
    // The core takes ownership of the file in `runCore`.
    var file_kept = true;
    defer if (file_kept) {
        journal.close();
        gpa.destroy(journal);
    };
    const spill = if (session_dir) |dir| serve.spillFor(arena, io, dir, session_id) catch |err|
        fail("cannot find the directory for sessions: {t}", .{err}) else null;

    const agent_dirs = try agents.defaults(arena, init.environ_map, config_dir);
    const found_agents = try serve.findAgents(arena, io, init.environ_map, cwd, agent_dirs, settings.agents);
    for (found_agents.notices) |text| try problems.append(arena, .{ .source = .agents, .text = text });

    // A flag wins over the session, and the session over the default agent.
    const root_agent = found_agents.root;
    var name: []const u8 = root_agent.model orelse "";
    catalogs.model = name;
    var level = root_agent.thinking orelse protocol.default_level;
    var root_cwd: ?[]const u8 = null;
    if (earlier) |earlier_session| {
        if (earlier_session.selection) |selection| {
            level = selection.level;
            if (parsed.model == null) try catalogs.addPending(arena, &loaded, selection.model);
            if (models.indexOf(loaded.models, selection.model) != null or serve.isFake(selection.model)) {
                name = try arena.dupe(u8, selection.model);
            } else {
                try events.append(
                    arena,
                    try protocol.Notice.initPlain(
                        arena,
                        .err,
                        try arena.print("the model {s} of the session is not known", .{selection.model}),
                    ),
                );
            }
        }
        if (earlier_session.cwd) |path| {
            if (session_dirs.dirExists(io, path)) {
                root_cwd = try arena.dupe(u8, path);
            } else {
                journal.changeDir(cwd) catch |err| {
                    logging.writeFileOnly(.warn, .core, "cannot update session cwd: {t}", .{err});
                };
            }
        }
    }
    if (moved_from) |from_cwd| {
        const text = if (from_cwd.len > 0)
            try arena.print("moved session from {s} to {s}", .{ from_cwd, cwd })
        else
            try arena.print("moved session to {s}", .{cwd});
        try events.append(arena, try protocol.Notice.initPlain(arena, .info, text));
    }
    name = parsed.model orelse name;
    level = parsed.level orelse level;
    try catalogs.addPending(arena, &loaded, name);
    const entries = try serve.entriesFor(arena, &loaded, name);
    catalogs.fake = entries.len > loaded.models.len;
    const started = try serve.startModel(arena, &loaded, entries, name);
    const catalog_waits = for (try catalogs.waiting(arena)) |provider| {
        if (loaded.provider(provider) != null) break true;
    } else false;
    if (started.notice) |text| {
        if (started.unknown and parsed.model != null and parsed.session != .id and !catalog_waits) fail("{s}", .{text});
        try events.append(arena, try protocol.Notice.initPlain(arena, .err, text));
    }
    if (started.model == null and !catalog_waits) {
        try problems.append(
            arena,
            .{
                .source = .models,
                .text = "No models available.",
            },
        );
    }

    const sandboxed = sandbox.supported and settings.sandbox != null;
    const runtime_dir: ?runtime.Runtime = runtime.Runtime.create(
        gpa,
        arena,
        io,
        init.environ_map,
        session_id,
        if (sandboxed) .{ .program = exe, .name = sandbox.launcher_name } else null,
    ) catch |err| runtime: {
        if (sandboxed) fail("cannot pin the sandbox launcher: {t}", .{err});
        try problems.append(arena, .{
            .source = .sandbox,
            .text = try arena.print("other UIs cannot connect: cannot make the runtime directory: {t}", .{err}),
        });
        break :runtime null;
    };
    defer if (runtime_dir) |staged| runtime.removeRoot(io, staged.root);
    var shim_set: ?*shims.Shims = null;
    defer if (shim_set) |set| set.destroy();
    var limits = try serve.sandboxFor(gpa, arena, io, .{
        .cwd = cwd,
        .runtime = runtime_dir,
        .environ = init.environ_map,
        .specs = if (settings.sandbox) |spec| try arena.dupe(sandbox.Spec, &.{spec}) else &.{},
        .judge = if (host) |found| found.judge() else null,
        .sessions_root = sessions_root,
        .output = if (spill) |found| found.path else null,
    }, &problems, &shim_set);
    defer if (limits) |found| if (found.watch) |watch| watch.stop();
    const auth_path: ?[]const u8 = auth.filePath(arena, init.environ_map) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => null,
    };
    const servers: ?*mcp.Servers = if (settings.mcp.len > 0)
        try mcp.Servers.init(gpa, io, settings.mcp, init.environ_map, .{
            .auth_path = auth_path,
            .listings_dir = mcp.listingsDir(arena, init.environ_map) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoHome => null,
            },
            .cwd = cwd,
            .sandbox = if (limits) |*found| found else null,
            .roots = &roots,
            .proxies = proxies,
        })
    else
        null;
    defer if (servers) |found| found.deinit();
    if (servers) |found| registry.dynamic = found.dynamic();
    const skill_dirs = try resources.expand(arena, init.environ_map, cwd, settings.resources.skills);
    var skill_cache: FileCache = .{ .gpa = gpa };
    defer skill_cache.deinit();
    const found_skills = try skills.find(arena, io, &skill_cache, skill_dirs);
    for (found_skills.notices) |text| try problems.append(arena, .{ .source = .skills, .text = text });

    var context_cache: FileCache = .{ .gpa = gpa };
    defer context_cache.deinit();
    const docs_section = if (docs_dir) |path| try docs.section(arena, path) else "";
    const sandbox_section = if (limits) |found| try found.policy.describe(arena) else "";
    var prompt_source: system_prompt.Source = .{
        .io = io,
        .cwd = cwd,
        .config_dir = config_dir,
        .context = settings.resources.context,
        .context_cache = &context_cache,
        .skills = skill_dirs,
        .skill_cache = &skill_cache,
        .agents = try agents.section(arena, found_agents.definitions),
        .docs = docs_section,
        .sandbox = sandbox_section,
    };
    agent_kinds.definitions = found_agents.definitions;
    agent_kinds.root_agent = found_agents.root;
    var replacer: serve.Replacer = .{
        .env = init.environ_map,
        .restart_id = if (taken.as(serve.Replacer.State, arena)) |state| state.restart_id else null,
        .io = io,
        .gpa = gpa,
        .exe = exe,
        .args = own_args,
        .stdio = .init(parsed.stdio),
    };

    const Fake = if (fake_provider.enabled) fake_provider.Fake else void;
    var fake: Fake = if (fake_provider.enabled) .{ .io = io, .cwd = cwd } else {};
    var session_env: serve.SessionEnv = .{
        .gpa = gpa,
        .io = io,
        .environ = init.environ_map,
        .limits = if (limits) |*found| found else null,
        .prompt_source = &prompt_source,
        .skill_specs = settings.resources.skills,
        .agent_dirs = agent_dirs,
        .agent_settings = settings.agents,
        .spill = if (spill) |found| found.path else null,
    };
    defer session_env.deinit();
    var table: std.ArrayList(Core.NamedProvider) = .empty;
    if (fake_provider.enabled and entries.len > loaded.models.len) {
        try table.append(arena, .{ .name = config.fake_provider, .provider = fake.asProvider() });
    }
    var auth_commands: auth.Commands = try .init(
        gpa,
        io,
        init.environ_map,
        settings.auth,
        loaded.providers,
        .fromSeconds(30),
    );
    defer auth_commands.deinit();
    catalogs.auth_commands = &auth_commands;

    const clients = try arena.alloc(http_provider.Http, loaded.providers.len);
    var opened: usize = 0;
    defer for (clients[0..opened]) |*client| client.deinit();
    for (loaded.providers, clients) |provider, *client| {
        var headers: std.ArrayList(std.http.Header) = .empty;
        for (provider.headers) |header| {
            try headers.append(arena, .{ .name = header.name, .value = header.value });
        }
        client.* = try .init(gpa, io, .{
            .url = provider.url,
            .token = provider.token,
            .pending_token = auth_commands.find(provider.name),
            .credential_header = provider.credential_header,
            .headers = headers.items,
            .session_header = provider.session_header,
            .roots = &roots,
            .proxies = proxies,
        });
        opened += 1;
        try table.append(arena, .{ .name = provider.name, .provider = client.asProvider() });
    }

    var reloader: serve.Reloader = .{
        .gpa = gpa,
        .io = io,
        .environ = init.environ_map,
        .cwd = cwd,
        .config_dir = config_dir,
        .init_path = init_path,
        .lua_path = lua_path,
        .exe = exe,
        .docs_dir = docs_dir,
        .docs_section = docs_section,
        .sandbox_section = sandbox_section,
        .defaults = defaults,
        .agent_dirs = agent_dirs,
        .initial_settings = settings,
        .fingerprint = fingerprint,
        .skill_cache = &skill_cache,
        .context_cache = &context_cache,
        .limits = if (limits) |*found| found else null,
        .servers = servers,
        .session_env = &session_env,
        .shim_set = shim_set,
        .auth_commands = if (auth_commands.entries.len > 0) &auth_commands else null,
        .initial_host = host,
    };
    defer reloader.deinit();

    if (!catalogs.hasWork()) catalogs.releaseTransient();
    if (session_log) |file| {
        logTo(io, file) catch |err| fail("cannot write the log of the session: {t}", .{err});
        logging.setStderrMode(.all);
    }
    file_kept = false;
    try serve.runCore(init, .{
        .replacer = &replacer,
        .reloader = &reloader,
        .auth_commands = if (auth_commands.entries.len > 0) &auth_commands else null,
        .catalogs = if (catalogs.hasWork()) &catalogs else null,
        .models = entries,
        .model = started.model,
        .transcription = settings.transcription,
        .level = level,
        .providers = table.items,
        .registry = &registry,
        .host = host,
        .shim_set = shim_set,
        .runtime = runtime_dir,
        .stdio = parsed.stdio,
        .problems = problems.items,
        .events = events.items,
        .cwd = cwd,
        .sandbox = if (limits) |*found| found else null,
        .environ = if (limits) |*found| try serve.commandEnviron(
            arena,
            init.environ_map,
            &found.policy,
            if (shim_set) |set| set.bin else null,
        ) else init.minimal.environ,
        .prompt = &prompt_source,
        .session_id = session_id,
        .places = session_env.builder(),
        .journal = journal,
        .earlier = &earlier,
        .root_cwd = root_cwd,
        .compaction = settings.compaction,
        .limits = settings.limits,
        .lua = settings.lua,
        .servers = servers,
        .session_dir = session_dir,
        .spill = spill,
        .agents = &agent_kinds,
    });
    if (session_dir) |dir| Journal.compressSession(gpa, io, dir, session_id) catch |err| {
        logging.writeFileOnly(.err, .core, "cannot compress the session: {t}", .{err});
    };
}

test {
    _ = @import("base/borrowed.zig");
    _ = @import("base/handover.zig");
    _ = @import("base/JsonFields.zig");
    _ = @import("base/Latch.zig");
    _ = @import("base/locked.zig");
    _ = @import("base/ref_counted.zig");
    _ = @import("testing/GuardAllocator.zig");
    _ = @import("base/browser.zig");
    _ = @import("base/cli.zig");
    _ = @import("base/paths.zig");
    _ = @import("base/pending.zig");
    _ = @import("runtime/peer.zig");
    _ = @import("runtime/runtime.zig");
    _ = @import("base/log.zig");
    _ = @import("lua/library.zig");
    _ = @import("lua/types_test.zig");
    _ = @import("tui/spinner.zig");
    _ = @import("protocol/status.zig");
    _ = @import("tui/keys.zig");
    _ = @import("tui/layout.zig");
    _ = @import("protocol/actions.zig");
    _ = @import("core/Surfaces.zig");
    _ = @import("core/Vars.zig");
    _ = @import("protocol/dialog.zig");
    _ = @import("protocol/options.zig");
    _ = @import("core/core.zig");
    _ = @import("core/partial_json.zig");
    _ = @import("core/Outbox.zig");
    _ = @import("core/Loop.zig");
    _ = @import("core/Agent.zig");
    _ = @import("core/tree.zig");
    _ = @import("core/Turn.zig");
    _ = @import("core/replay.zig");
    _ = @import("app/attach.zig");
    _ = @import("app/child.zig");
    _ = @import("app/client.zig");
    _ = @import("app/commands.zig");
    _ = @import("app/flags.zig");
    _ = @import("sandbox/denials.zig");
    _ = @import("core/compaction.zig");
    _ = @import("core/cache.zig");
    _ = @import("core/ContentQueue.zig");
    _ = @import("core/ConverterPool.zig");
    _ = @import("core/DeferredContent.zig");
    _ = @import("providers/config.zig");
    _ = @import("providers/auth.zig");
    _ = @import("providers/catalog.zig");
    _ = @import("protocol/content.zig");
    _ = @import("protocol/result.zig");
    _ = @import("tools/image_size.zig");
    _ = @import("tui/editor.zig");
    _ = @import("tui/clipboard.zig");
    _ = @import("lua/extension.zig");
    _ = @import("lua/content.zig");
    _ = @import("lua/lua.zig");
    _ = @import("lua/result.zig");
    _ = @import("lua/stages.zig");
    _ = @import("lua/read.zig");
    _ = @import("lua/LuaActor.zig");
    _ = @import("providers/models.zig");
    _ = @import("protocol/codegen.zig");
    _ = @import("web/codegen.zig");
    _ = @import("protocol/protocol.zig");
    _ = @import("providers/provider.zig");
    _ = @import("providers/strict.zig");
    _ = @import("tui/completion.zig");
    _ = @import("tui/view/completion.zig");
    _ = @import("tools/file_attachment.zig");
    _ = @import("tools/registry.zig");
    _ = @import("tools/mcp.zig");
    _ = @import("net/oauth.zig");
    _ = @import("net/http.zig");
    _ = @import("net/proxy.zig");
    _ = @import("net/tls.zig");
    _ = @import("net/ws.zig");
    _ = @import("app/remote.zig");
    _ = @import("app/serve.zig");
    _ = @import("app/docs_test.zig");
    _ = @import("app/session_cmd.zig");
    _ = @import("sandbox/sandbox.zig");
    _ = @import("session/Journal.zig");
    _ = @import("session/crash_test.zig");
    _ = @import("session/dirs.zig");
    _ = @import("session/list.zig");
    _ = @import("session/search.zig");
    _ = @import("web/web.zig");
    _ = @import("web/Bridge.zig");
    _ = @import("web/web_push.zig");
    _ = @import("web/Subscribers.zig");
    _ = @import("web/Watcher.zig");
    _ = @import("providers/http.zig");
    _ = @import("providers/deepgram_listen.zig");
    _ = @import("providers/net_test.zig");
    _ = @import("providers/fake.zig");
    _ = @import("testing.zig");
    _ = @import("testing/Sim.zig");
    _ = @import("testing/TempDir.zig");
    _ = @import("base/tripwire.zig");
    _ = @import("tools/tools.zig");
    _ = @import("tui/icons.zig");
    _ = @import("tui/svg.zig");
    _ = @import("tui/Conversions.zig");
    _ = @import("tui/images.zig");
    _ = @import("tui/folds.zig");
    _ = @import("tui/transcript.zig");
    _ = @import("tui/local_time.zig");
    _ = @import("base/trace.zig");
    _ = @import("markdown/markdown.zig");
    _ = @import("markdown/source.zig");
    _ = @import("tui/text/syntax.zig");
    _ = @import("tui/options.zig");
    _ = @import("prompt/prompt.zig");
    _ = @import("prompt/docs.zig");
    _ = @import("sandbox/shims.zig");
    _ = @import("prompt/context.zig");
    _ = @import("prompt/FileCache.zig");
    _ = @import("prompt/skills.zig");
    _ = @import("prompt/resources.zig");
    _ = @import("prompt/agents.zig");
    _ = @import("mermaid/drawing.zig");
    _ = @import("mermaid/flowchart.zig");
    _ = @import("mermaid/graph.zig");
    _ = @import("mermaid/graph_layout.zig");
    _ = @import("mermaid/lex.zig");
    _ = @import("mermaid/style.zig");
    _ = @import("mermaid/mermaid.zig");
    _ = @import("mermaid/scene.zig");
    _ = @import("mermaid/sequence.zig");
    _ = @import("mermaid/sequence_layout.zig");
    _ = @import("mermaid/state.zig");
    _ = @import("mermaid/svg.zig");
    _ = @import("tui/mermaid/canvas.zig");
    _ = @import("tui/mermaid/line_art.zig");
    _ = @import("tui/view/diagram.zig");
    _ = @import("tui/view/markdown.zig");
    _ = @import("tui/tui.zig");
    _ = @import("tui/chrome.zig");
    _ = @import("tui/view/row.zig");
    _ = @import("tui/view/tab_bar.zig");
    _ = @import("tui/view/border.zig");
    _ = @import("tui/view/dialog.zig");
    _ = @import("tui/view/Info.zig");
    _ = @import("tui/view/root.zig");
    _ = @import("tui/view/testing.zig");
    _ = @import("tui/view/text.zig");
    _ = @import("tui/view/gutter.zig");
    _ = @import("tui/view/selection.zig");
    _ = @import("tui/view/body.zig");
    _ = @import("tui/view/sections.zig");
    _ = @import("tui/view/box.zig");
    _ = @import("tui/view/tool.zig");
    _ = @import("tui/view/transcript.zig");
    _ = @import("tui/view/Memo.zig");
    _ = @import("session/Store.zig");
    _ = @import("protocol/attachments.zig");
    _ = @import("protocol/wire.zig");
    _ = @import("base/CountingAllocator.zig");
    _ = @import("core/RuntimeGate.zig");
    _ = @import("core/Session.zig");
    _ = @import("net/sse.zig");
    _ = @import("protocol/codegen/markdown.zig");
    _ = @import("protocol/codegen/typescript.zig");
    _ = @import("protocol/meter.zig");
    _ = @import("providers/anthropic_messages.zig");
    _ = @import("providers/chain.zig");
    _ = @import("providers/chat_completions.zig");
    _ = @import("providers/decisions.zig");
    _ = @import("providers/gemini.zig");
    _ = @import("providers/openai_responses.zig");
    _ = @import("providers/openai_transcriptions.zig");
    _ = @import("tools/CallOutput.zig");
    _ = @import("tools/OutputFile.zig");
    _ = @import("tools/agent.zig");
    _ = @import("tools/bash.zig");
    _ = @import("tools/cd.zig");
    _ = @import("tools/diff.zig");
    _ = @import("tools/display.zig");
    _ = @import("tools/edit.zig");
    _ = @import("tools/job.zig");
    _ = @import("tools/lua.zig");
    _ = @import("tools/read.zig");
    _ = @import("tools/schema.zig");
    _ = @import("tools/staged.zig");
    _ = @import("tools/skill.zig");
    _ = @import("tools/write.zig");
    _ = @import("tui/Keymap.zig");
    _ = @import("tui/Workspace.zig");
    _ = @import("tui/png.zig");
    _ = @import("tui/search.zig");
    _ = @import("tui/view/copy_button.zig");
    _ = @import("tui/view/keycaps.zig");
    _ = @import("tui/view/mouse.zig");
    _ = @import("web/Cores.zig");
}

test "every test declared in src is in the test build" {
    if (test_support.filtered) return error.SkipZigTest;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var compiled: std.StringHashMapUnmanaged(void) = .empty;
    for (builtin.test_functions) |test_fn| try compiled.put(arena, test_fn.name, {});

    var src = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer src.close(io);
    var walker = try src.walkSelectively(arena);
    defer walker.deinit();
    var missing: std.ArrayList(u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            const skip = entry.basename[0] == '.' or std.mem.eql(u8, entry.basename, "node_modules");
            if (!skip) try walker.enter(io, entry);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.eql(u8, entry.path, "test_runner.zig") or std.mem.eql(u8, entry.path, "test_timing.zig")) continue;
        const text = try entry.dir.readFileAlloc(io, entry.basename, arena, .limited(64 << 20));
        const module = try std.mem.replaceOwned(u8, arena, entry.path[0 .. entry.path.len - ".zig".len], "/", ".");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len <= "test  {".len) continue;
            if (!std.mem.startsWith(u8, line, "test ") or !std.mem.endsWith(u8, line, " {")) continue;
            const label = line["test ".len .. line.len - " {".len];
            const full = if (label[0] == '"')
                try arena.print("{s}.test.{s}", .{ module, try std.zig.string_literal.parseAlloc(arena, label) })
            else
                try arena.print("{s}.decltest.{s}", .{ module, label });
            if (!compiled.contains(full)) try missing.print(arena, "{s}\n", .{full});
        }
    }
    try testing.expectEqualStrings("", missing.items);
}

const testing = std.testing;
