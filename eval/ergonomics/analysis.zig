const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Session = @import("../Session.zig");
const Str = Session.Str;
const Episode = @import("Episode.zig");
const Report = @import("Report.zig");

const Group = enum { model, provider, revision, config, project, role, tool, origin, namespace, day };
const Options = struct {
    json: bool = false,
    episodes: bool = false,
    split: ?i64 = null,
    group: ?Group = null,
    filter: Report.Filter = .{},

    fn parse(self: *Options, arg: Str) !void {
        if (std.mem.eql(u8, arg, "--json")) {
            self.json = true;
            return;
        }
        if (std.mem.eql(u8, arg, "--episodes")) {
            self.episodes = true;
            return;
        }
        const i = std.mem.findScalar(u8, arg, '=') orelse return error.ExpectedValue;
        const value = arg[i + 1 ..];
        const key = arg[2..i];
        if (std.mem.eql(u8, key, "group")) {
            self.group = std.meta.stringToEnum(Group, value) orelse return error.BadGroup;
            return;
        }
        if (std.mem.eql(u8, key, "split")) {
            self.split = try std.fmt.parseInt(i64, value, 10);
            return;
        }
        inline for (comptime std.meta.tags(std.meta.FieldEnum(Report.Filter))) |tag| {
            const name = @tagName(tag);
            if (std.mem.eql(u8, key, name)) {
                @field(self.filter, name) = if (@FieldType(Report.Filter, name) == i64) blk: {
                    break :blk try std.fmt.parseInt(i64, value, 10);
                } else value;
                return;
            }
        }
        return error.UnknownOption;
    }
};

pub fn analyze(init: std.process.Init, args: []const Str, comptime detect: anytype) !void {
    const arena = init.arena.allocator();
    var opts: Options = .{};
    var paths: std.ArrayList(Str) = .empty;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--")) try opts.parse(arg) else try paths.append(arena, arg);
    }
    if (paths.items.len == 0) return error.ExpectedJournalOrDirectory;
    if (opts.json and (opts.episodes or opts.group != null)) return error.LocalOnly;
    if (opts.split != null and opts.group != null) return error.ChooseOneGrouping;
    var buf: [8192]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buf);
    var run: Analysis = .{ .arena = arena, .opts = opts, .writer = &stdout.interface };
    for (paths.items) |path| {
        if (Session.isJournal(path)) {
            try run.file(init.io, path, detect);
            continue;
        }
        var dir = try Io.Dir.cwd().openDir(init.io, path, .{ .iterate = true });
        defer dir.close(init.io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(init.io)) |entry| {
            if (entry.kind != .file or !Session.isJournal(entry.path)) continue;
            try run.file(init.io, try Io.Dir.path.join(arena, &.{ path, entry.path }), detect);
        }
    }
    try run.finish();
    try stdout.interface.flush();
}

const Analysis = struct {
    arena: Allocator,
    opts: Options,
    writer: *Io.Writer,
    total: Report = .{},
    after: Report = .{},
    groups: std.StringHashMapUnmanaged(*Report) = .empty,

    fn file(self: *Analysis, io: Io, path: Str, comptime detect: anytype) !void {
        var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer memory.deinit();
        const a = memory.allocator();
        const session = Session.load(a, io, path) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                self.total.skipped += 1;
                if (!self.opts.json) std.log.warn("skipped {s} ({t})", .{ path, err });
                return;
            },
        };
        const items = try detect(a, session);
        var filter = self.opts.filter;
        if (self.opts.episodes) for (items) |item| {
            const turn = session.turns[item.call.turn];
            if (!filter.accepts(session, turn) or !filter.includes(item.call)) continue;
            try self.writer.print("{s} turn={d} call={s} result={?d} {t} {d} {s} {s}\n", .{
                path,
                turn.id,
                item.call.id,
                item.call.result,
                item.kind,
                item.magnitude,
                if (item.kind == .recovery) @tagName(item.outcome) else "-",
                item.call.name,
            });
        };
        if (self.opts.split) |split| {
            filter.until = @min(filter.until, split);
            try self.total.include(a, session, items, filter);
            filter = self.opts.filter;
            filter.from = @max(filter.from, split);
            try self.after.include(a, session, items, filter);
        } else {
            try self.total.include(a, session, items, filter);
        }
        if (self.opts.group) |group| try self.groupBy(a, session, items, group);
    }

    fn groupBy(self: *Analysis, a: Allocator, session: Session, items: []const Episode, group: Group) !void {
        var keys: std.StringHashMapUnmanaged(void) = .empty;
        const base = self.opts.filter;
        switch (group) {
            .tool, .namespace, .origin => for (session.calls) |call| {
                if (!base.includes(call) or !base.accepts(session, session.turns[call.turn])) continue;
                const key = switch (group) {
                    .tool => call.name,
                    .namespace => call.name[0 .. std.mem.find(u8, call.name, "__") orelse continue],
                    else => if (call.parent == null) "model" else "script",
                };
                try keys.put(a, key, {});
            },
            else => for (session.turns) |turn| {
                if (!base.accepts(session, turn)) continue;
                const key = switch (group) {
                    .model => turn.model,
                    .provider => turn.model[0 .. std.mem.findScalar(u8, turn.model, '/') orelse 0],
                    .revision => session.revision,
                    .config => session.config,
                    .project => session.project,
                    .role => if (session.meta.parent == null) "root" else "child",
                    .day => try a.print("{d}", .{@divFloor(turn.time, std.time.ms_per_day)}),
                    else => unreachable,
                };
                try keys.put(a, key, {});
            },
        }
        var iter = keys.keyIterator();
        while (iter.next()) |key| {
            const entry = try self.groups.getOrPut(self.arena, key.*);
            if (!entry.found_existing) {
                entry.key_ptr.* = try self.arena.dupe(u8, key.*);
                entry.value_ptr.* = try self.arena.create(Report);
                entry.value_ptr.*.* = .{};
            }
            var filter = base;
            switch (group) {
                .day => {
                    const start = try std.fmt.parseInt(i64, key.*, 10) * std.time.ms_per_day;
                    filter.from = @max(filter.from, start);
                    filter.until = @min(filter.until, start + std.time.ms_per_day);
                },
                inline else => |field| @field(filter, @tagName(field)) = key.*,
            }
            try entry.value_ptr.*.include(a, session, items, filter);
        }
    }

    fn finish(self: *Analysis) !void {
        if (self.opts.json) {
            if (self.opts.split != null) {
                try std.json.Stringify.value(.{ .before = self.total, .after = self.after }, .{}, self.writer);
            } else try std.json.Stringify.value(self.total, .{}, self.writer);
            return self.writer.writeByte('\n');
        }
        if (self.opts.split != null) try self.writer.writeAll("Before\n");
        try self.total.print(self.writer);
        if (self.opts.split != null) {
            try self.writer.writeAll("After\n");
            try self.after.print(self.writer);
        }
        const keys = try self.arena.alloc(Str, self.groups.count());
        var it = self.groups.keyIterator();
        for (keys) |*key| key.* = (it.next() orelse unreachable).*;
        std.mem.sort(Str, keys, {}, less);
        for (keys) |key| {
            try self.writer.print("\n{s}\n", .{if (key.len > 0) key else "(unknown)"});
            const report = self.groups.get(key) orelse unreachable;
            try report.print(self.writer);
        }
    }

    fn less(_: void, a: Str, b: Str) bool {
        return std.mem.lessThan(u8, a, b);
    }
};
