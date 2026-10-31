const std = @import("std");
const os = @import("os.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Context = struct {
    io: Io,
    /// Absolute real path of the working directory.
    root: []const u8,
    abort: *const std.atomic.Value(bool),

    fn rootDir(self: Context) !std.Io.Dir {
        return std.Io.Dir.openDirAbsolute(self.io, self.root, .{});
    }
};

pub const Result = struct {
    text: []const u8,
    display: []const u8,
    is_error: bool,
    elapsed_ns: ?u64 = null,
};

pub const Definition = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
};

pub const definitions = [_]Definition{
    .{
        .name = "read",
        .description =
        \\Read files from the working directory. For each file the result has a
        \\header and one line per source line, formatted LINE:OFFSET| text. OFFSET
        \\is the 0-based byte offset of the first byte of that line; pass it to
        \\edit as pos. start and end are 1-based inclusive line numbers. Output is
        \\capped at 2000 lines or 50 KB per call, and the output then says which
        \\start to use to continue. A missing, unreadable or binary file is
        \\reported for that file only. Paths outside the working directory are
        \\rejected.
        ,
        .parameters_json =
        \\{"type":"object","properties":{"files":{"type":"array","items":{"type":"object","properties":{"path":{"type":"string"},"start":{"type":"integer"},"end":{"type":"integer"}},"required":["path"]}}},"required":["files"]}
        ,
    },
    .{
        .name = "write",
        .description =
        \\Write a file in the working directory. Parent directories are created
        \\and an existing file is overwritten. Paths outside the working
        \\directory are rejected.
        ,
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}
        ,
    },
    .{
        .name = "edit",
        .description =
        \\Replace text in existing files. pos is a 0-based byte offset in the file
        \\as it is on disk; take it from the OFFSET column of read output. The
        \\bytes at pos with the length of old must equal old; an empty old inserts
        \\new at pos. Changes in one file must not overlap. All changes are
        \\validated first and nothing is written when any change fails. Paths
        \\outside the working directory are rejected.
        ,
        .parameters_json =
        \\{"type":"object","properties":{"files":{"type":"array","items":{"type":"object","properties":{"path":{"type":"string"},"changes":{"type":"array","items":{"type":"object","properties":{"pos":{"type":"integer"},"old":{"type":"string"},"new":{"type":"string"}},"required":["pos","old","new"]}}},"required":["path","changes"]}}},"required":["files"]}
        ,
    },
    .{
        .name = "bash",
        .description =
        \\Run a command with bash -c. command, timeout (whole seconds, 1 to 600)
        \\and cwd are required; cwd must be inside the working directory. Stdin is
        \\empty and stdout and stderr are merged. The process group is killed on
        \\timeout or on user interrupt. The result is the last 2000 lines or 50 KB
        \\of output, then a status line with the exit code and elapsed time. A
        \\non-zero exit code is a normal result, not an error.
        ,
        .parameters_json =
        \\{"type":"object","properties":{"command":{"type":"string"},"timeout":{"type":"integer"},"cwd":{"type":"string"}},"required":["command","timeout","cwd"]}
        ,
    },
};

pub fn run(ctx: Context, arena: Allocator, name: []const u8, args_json: []const u8) Result {
    if (std.mem.eql(u8, name, "read")) return readFiles(ctx, arena, args_json);
    if (std.mem.eql(u8, name, "write")) return writeFile(ctx, arena, args_json);
    if (std.mem.eql(u8, name, "edit")) return editFiles(ctx, arena, args_json);
    if (std.mem.eql(u8, name, "bash")) return runBash(ctx, arena, args_json);
    return fail(arena, "unknown tool: {s}", .{name});
}

const max_output_lines = 2000;
const max_output_bytes = 50 * 1024;
const max_file_bytes = 64 * 1024 * 1024;

fn fail(arena: Allocator, comptime fmt: []const u8, args: anytype) Result {
    const text = std.fmt.allocPrint(arena, fmt, args) catch "out of memory";
    return .{ .text = text, .display = text, .is_error = true };
}

fn appendFmt(arena: Allocator, list: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) void {
    list.print(arena, fmt, args) catch {};
}

fn parseObject(arena: Allocator, json: []const u8) ?ObjectMap {
    const parsed = std.json.parseFromSlice(Value, arena, json, .{}) catch return null;
    return switch (parsed.value) {
        .object => |object| object,
        else => null,
    };
}

fn asString(value: Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn stringField(object: ObjectMap, name: []const u8) ?[]const u8 {
    return switch (object.get(name) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn intField(object: ObjectMap, name: []const u8) ?i64 {
    return switch (object.get(name) orelse return null) {
        .integer => |number| number,
        else => null,
    };
}

fn arrayField(object: ObjectMap, name: []const u8) ?std.json.Array {
    return switch (object.get(name) orelse return null) {
        .array => |array| array,
        else => null,
    };
}

fn asObject(value: Value) ?ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

const PathError = error{ OutsideRoot, FileNotFound, AccessDenied, Symlink, Unexpected } || Allocator.Error;

fn pathMessage(err: PathError) []const u8 {
    return switch (err) {
        error.OutsideRoot => "path is outside the working directory",
        error.FileNotFound => "no such file or directory",
        error.AccessDenied => "permission denied",
        error.Symlink => "cannot write through a symbolic link",
        error.Unexpected => "cannot resolve the path",
        error.OutOfMemory => "out of memory",
    };
}

fn absolutePath(ctx: Context, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (std.fs.path.isAbsolute(path)) return arena.dupe(u8, path);
    return std.fs.path.join(arena, &.{ ctx.root, path });
}

fn stripRoot(root: []const u8, path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, root)) return null;
    if (path.len == root.len) return "";
    if (path[root.len] != std.fs.path.sep) return null;
    return path[root.len + 1 ..];
}

/// Real path of an existing entry, as a path relative to the root.
fn resolveExisting(ctx: Context, arena: Allocator, path: []const u8) PathError![]const u8 {
    const abs = try absolutePath(ctx, arena, path);
    const real = std.Io.Dir.realPathFileAbsoluteAlloc(ctx.io, abs, arena) catch |err| return switch (err) {
        error.FileNotFound, error.AccessDenied, error.AccessDenied => err,
        else => error.Unexpected,
    };
    return stripRoot(ctx.root, real) orelse error.OutsideRoot;
}

/// Real path of a new file, checked through its nearest existing parent.
fn resolveNew(ctx: Context, arena: Allocator, path: []const u8) PathError![]const u8 {
    const abs = try absolutePath(ctx, arena, path);
    var prefix = abs;
    while (true) {
        const real = std.Io.Dir.realPathFileAbsoluteAlloc(ctx.io, prefix, arena) catch |err| switch (err) {
            error.FileNotFound => {
                const parent = std.fs.path.dirname(prefix) orelse return error.Unexpected;
                if (parent.len == prefix.len) return error.Unexpected;
                prefix = parent;
                continue;
            },
            error.AccessDenied => return error.AccessDenied,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unexpected,
        };
        const rest = std.mem.trimStart(u8, abs[prefix.len..], std.fs.path.sep_str);
        // realpath reports a dangling symlink as missing, so a component that does
        // not exist yet is checked for a link before the file is created through it.
        if (rest.len != 0) {
            var probe: []const u8 = real;
            var components = std.mem.splitScalar(u8, rest, std.fs.path.sep);
            while (components.next()) |component| {
                if (component.len == 0) continue;
                probe = try std.fs.path.join(arena, &.{ probe, component });
                const stat = std.Io.Dir.statFile(.cwd(), ctx.io, probe, .{ .follow_symlinks = false }) catch continue;
                if (stat.kind == .sym_link) return error.Symlink;
            }
        }
        const full = if (rest.len == 0) real else try std.fs.path.resolve(arena, &.{ real, rest });
        return stripRoot(ctx.root, full) orelse error.OutsideRoot;
    }
}

fn subPath(rel: []const u8) []const u8 {
    return if (rel.len == 0) "." else rel;
}

fn ioMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "no such file or directory",
        error.AccessDenied => "permission denied",
        error.IsDir => "is a directory",
        error.NotDir => "not a directory",
        error.StreamTooLong => "file too large",
        else => @errorName(err),
    };
}

fn lineCount(data: []const u8) usize {
    if (data.len == 0) return 0;
    var count: usize = 0;
    for (data) |byte| {
        if (byte == '\n') count += 1;
    }
    if (data[data.len - 1] != '\n') count += 1;
    return count;
}

fn readFiles(ctx: Context, arena: Allocator, args_json: []const u8) Result {
    const args = parseObject(arena, args_json) orelse return fail(arena, "read: arguments must be a JSON object", .{});
    const files = arrayField(args, "files") orelse return fail(arena, "read: \"files\" must be an array", .{});

    var dir = ctx.rootDir() catch |err| return fail(arena, "read: {s}", .{ioMessage(err)});
    defer dir.close(ctx.io);

    const Entry = struct {
        path: []const u8,
        spec: ObjectMap,
        rel: ?[]const u8,
        failure: ?[]const u8,
    };
    var entries: std.ArrayList(Entry) = .empty;
    for (files.items) |item| {
        const spec = asObject(item) orelse return fail(arena, "read: every entry of \"files\" must be an object", .{});
        const path = stringField(spec, "path") orelse return fail(arena, "read: every entry of \"files\" needs a string \"path\"", .{});
        var entry: Entry = .{ .path = path, .spec = spec, .rel = null, .failure = null };
        if (resolveExisting(ctx, arena, path)) |rel| {
            entry.rel = rel;
        } else |err| {
            if (err == error.OutsideRoot) return fail(arena, "{s}", .{pathMessage(err)});
            entry.failure = pathMessage(err);
        }
        entries.append(arena, entry) catch {};
    }

    var out: std.ArrayList(u8) = .empty;
    var lines_emitted: usize = 0;
    var files_read: usize = 0;
    var cap: ?struct { line: usize, path: []const u8 } = null;

    for (entries.items) |entry| {
        if (cap != null) break;
        const spec = entry.spec;
        const rel = entry.rel orelse {
            appendFmt(arena, &out, "{s}: {s}\n", .{ entry.path, entry.failure orelse "cannot resolve the path" });
            continue;
        };
        const data = dir.readFileAlloc(ctx.io, subPath(rel), arena, .limited(max_file_bytes)) catch |err| {
            appendFmt(arena, &out, "{s}: {s}\n", .{ entry.path, ioMessage(err) });
            continue;
        };
        if (std.mem.indexOfScalar(u8, data, 0) != null) {
            appendFmt(arena, &out, "{s}: binary file\n", .{entry.path});
            continue;
        }

        const total = lineCount(data);
        const start_line = blk: {
            const start = intField(spec, "start") orelse break :blk 1;
            if (start < 1) break :blk 1;
            break :blk @min(@as(usize, @intCast(start)), @max(total, 1));
        };
        const end_line = blk: {
            const end = intField(spec, "end") orelse break :blk total;
            break :blk @min(@as(usize, @intCast(@max(end, 0))), total);
        };
        appendFmt(arena, &out, "== {s} (lines {d}-{d} of {d}) ==\n", .{ entry.path, if (total == 0) 0 else start_line, end_line, total });
        files_read += 1;

        var line_no: usize = 1;
        var offset: usize = 0;
        while (offset < data.len and line_no <= end_line) {
            const newline = std.mem.indexOfScalarPos(u8, data, offset, '\n') orelse data.len;
            if (line_no >= start_line) {
                const text = data[offset..newline];
                if (lines_emitted > 0 and (lines_emitted == max_output_lines or out.items.len + text.len + 32 > max_output_bytes)) {
                    cap = .{ .line = line_no, .path = entry.path };
                    break;
                }
                appendFmt(arena, &out, "{d}:{d}| {s}\n", .{ line_no, offset, text });
                lines_emitted += 1;
            }
            if (newline == data.len) break;
            offset = newline + 1;
            line_no += 1;
        }
    }

    if (cap) |capped| {
        appendFmt(
            arena,
            &out,
            "[output capped in {s}; continue with start={d}]\n",
            .{ capped.path, capped.line },
        );
    }

    const result: Result = .{
        .text = out.items,
        .display = std.fmt.allocPrint(arena, "read {d} file(s), {d} lines", .{ files_read, lines_emitted }) catch "read",
        .is_error = files_read == 0,
    };

    return result;
}

fn writeFile(ctx: Context, arena: Allocator, args_json: []const u8) Result {
    const args = parseObject(arena, args_json) orelse return fail(arena, "write: arguments must be a JSON object", .{});
    const path = stringField(args, "path") orelse return fail(arena, "write: \"path\" must be a string", .{});
    const content = stringField(args, "content") orelse return fail(arena, "write: \"content\" must be a string", .{});

    const rel = resolveNew(ctx, arena, path) catch |err| return fail(arena, "{s}", .{pathMessage(err)});

    var dir = ctx.rootDir() catch |err| return fail(arena, "write: {s}", .{ioMessage(err)});
    defer dir.close(ctx.io);

    if (std.fs.path.dirname(rel)) |parent| dir.createDirPath(ctx.io, parent) catch |err| {
        return fail(arena, "write: {s}: {s}", .{ path, ioMessage(err) });
    };
    dir.writeFile(ctx.io, .{ .sub_path = rel, .data = content }) catch |err| {
        return fail(arena, "write: {s}: {s}", .{ path, ioMessage(err) });
    };

    const text = std.fmt.allocPrint(arena, "wrote {d} bytes to {s}", .{ content.len, path }) catch "out of memory";
    return .{ .text = text, .display = text, .is_error = false };
}

const Change = struct {
    pos: usize,
    old: []const u8,
    new: []const u8,
};

const FilePlan = struct {
    path: []const u8,
    rel: []const u8,
    data: []const u8,
    changes: []const Change,
};

fn editFiles(ctx: Context, arena: Allocator, args_json: []const u8) Result {
    const args = parseObject(arena, args_json) orelse return fail(arena, "edit: arguments must be a JSON object", .{});
    const files = arrayField(args, "files") orelse return fail(arena, "edit: \"files\" must be an array", .{});

    var dir = ctx.rootDir() catch |err| return fail(arena, "edit: {s}", .{ioMessage(err)});
    defer dir.close(ctx.io);

    var plans: std.ArrayList(FilePlan) = .empty;
    for (files.items) |item| {
        const file = asObject(item) orelse return fail(arena, "edit: every entry of \"files\" must be an object", .{});
        const path = stringField(file, "path") orelse return fail(arena, "edit: every entry of \"files\" needs a string \"path\"", .{});
        const changes_value = arrayField(file, "changes") orelse return fail(arena, "edit: {s} needs an array \"changes\"", .{path});

        const rel = resolveExisting(ctx, arena, path) catch |err| {
            if (err == error.OutsideRoot) return fail(arena, "{s}", .{pathMessage(err)});
            return fail(arena, "edit: {s}: {s}", .{ path, pathMessage(err) });
        };
        for (plans.items) |plan| {
            if (std.mem.eql(u8, plan.rel, rel)) return fail(arena, "edit: {s} appears twice in one call", .{path});
        }
        const data = dir.readFileAlloc(ctx.io, subPath(rel), arena, .limited(max_file_bytes)) catch |err| {
            return fail(arena, "{s}: {s}", .{ path, ioMessage(err) });
        };

        var changes: std.ArrayList(Change) = .empty;
        for (changes_value.items, 0..) |change_value, index| {
            const change = asObject(change_value) orelse return fail(arena, "edit: {s} change {d} must be an object", .{ path, index + 1 });
            const pos = intField(change, "pos") orelse return fail(arena, "edit: {s} change {d} needs an integer \"pos\"", .{ path, index + 1 });
            const old = stringField(change, "old") orelse return fail(arena, "edit: {s} change {d} needs a string \"old\"", .{ path, index + 1 });
            const new = stringField(change, "new") orelse return fail(arena, "edit: {s} change {d} needs a string \"new\"", .{ path, index + 1 });
            if (pos < 0 or @as(usize, @intCast(pos)) > data.len) {
                return fail(arena, "edit: {s} change {d}: pos {d} is beyond the end of the file (length {d})", .{ path, index + 1, pos, data.len });
            }
            const at: usize = @intCast(pos);
            if (at + old.len > data.len or !std.mem.eql(u8, data[at .. at + old.len], old)) {
                const found = data[at..@min(data.len, at + 200)];
                return fail(arena, "edit: {s} change {d} does not match the file contents; found at pos {d}: \"{s}\"", .{ path, index + 1, at, found });
            }
            changes.append(arena, .{ .pos = at, .old = old, .new = new }) catch return fail(arena, "edit: out of memory", .{});
        }

        for (changes.items, 0..) |a, i| {
            for (changes.items[i + 1 ..], i + 1..) |b, j| {
                if (a.pos == b.pos) return fail(arena, "edit: {s} changes {d} and {d} both start at pos {d}", .{ path, i + 1, j + 1, a.pos });
                const a_end = a.pos + a.old.len;
                const b_end = b.pos + b.old.len;
                if (a.pos < b_end and b.pos < a_end) return fail(arena, "edit: {s} changes {d} and {d} overlap", .{ path, i + 1, j + 1 });
            }
        }

        plans.append(arena, .{ .path = path, .rel = rel, .data = data, .changes = changes.items }) catch return fail(arena, "edit: out of memory", .{});
    }

    var out: std.ArrayList(u8) = .empty;
    for (plans.items) |plan| {
        var content: std.ArrayList(u8) = .empty;
        content.appendSlice(arena, plan.data) catch return fail(arena, "edit: out of memory", .{});
        const order = arena.alloc(usize, plan.changes.len) catch return fail(arena, "edit: out of memory", .{});
        for (order, 0..) |*slot, i| slot.* = i;
        std.mem.sort(usize, order, plan.changes, struct {
            fn lessThan(changes: []const Change, a: usize, b: usize) bool {
                return changes[a].pos > changes[b].pos;
            }
        }.lessThan);
        for (order) |index| {
            const change = plan.changes[index];
            content.replaceRange(arena, change.pos, change.old.len, change.new) catch return fail(arena, "edit: out of memory", .{});
        }
        dir.writeFile(ctx.io, .{ .sub_path = subPath(plan.rel), .data = content.items }) catch |err| {
            return fail(arena, "{s}: {s}", .{ plan.path, ioMessage(err) });
        };
        appendFmt(arena, &out, "edited {s}: {d} change(s)\n", .{ plan.path, plan.changes.len });
    }

    if (out.items.len > 0 and out.items[out.items.len - 1] == '\n') out.items.len -= 1;
    return .{
        .text = out.items,
        .display = out.items,
        .is_error = false,
    };
}

/// Keeps the newest bytes of the output stream in a fixed ring.
const Tail = struct {
    buffer: []u8,
    start: usize = 0,
    len: usize = 0,
    truncated: bool = false,

    fn init(arena: Allocator) Tail {
        return .{ .buffer = arena.alloc(u8, max_output_bytes) catch &.{} };
    }

    fn write(self: *Tail, data: []const u8) void {
        if (self.buffer.len == 0) return;
        var rest = data;
        if (rest.len >= self.buffer.len) {
            rest = rest[rest.len - self.buffer.len ..];
            self.start = 0;
            self.len = 0;
            self.truncated = true;
        }
        const overflow = if (self.len + rest.len > self.buffer.len) self.len + rest.len - self.buffer.len else 0;
        if (overflow > 0) {
            self.start = (self.start + overflow) % self.buffer.len;
            self.len -= overflow;
            self.truncated = true;
        }
        var offset = (self.start + self.len) % self.buffer.len;
        var remaining = rest;
        while (remaining.len > 0) {
            const chunk = @min(remaining.len, self.buffer.len - offset);
            @memcpy(self.buffer[offset..][0..chunk], remaining[0..chunk]);
            offset = (offset + chunk) % self.buffer.len;
            self.len += chunk;
            remaining = remaining[chunk..];
        }
    }

    fn render(self: *Tail, arena: Allocator) []const u8 {
        if (self.len == 0) return "";
        var linear: std.ArrayList(u8) = .empty;
        const first = @min(self.len, self.buffer.len - self.start);
        linear.appendSlice(arena, self.buffer[self.start..][0..first]) catch return "";
        linear.appendSlice(arena, self.buffer[0 .. self.len - first]) catch return "";
        var data = linear.items;
        if (self.truncated) {
            if (std.mem.indexOfScalar(u8, data, '\n')) |index| data = data[index + 1 ..];
        }

        var end = data.len;
        if (end > 0 and data[end - 1] == '\n') end -= 1;
        var start = end;
        var seen: usize = 0;
        while (start > 0) {
            start -= 1;
            if (data[start] == '\n') {
                seen += 1;
                if (seen == max_output_lines) {
                    start += 1;
                    break;
                }
            }
        }
        while (start < end and (data[start] & 0xc0) == 0x80) start += 1;
        return data[start..end];
    }
};

fn lastLines(text: []const u8, max: usize) []const u8 {
    var end = text.len;
    if (end > 0 and text[end - 1] == '\n') end -= 1;
    var start = end;
    var seen: usize = 0;
    while (start > 0) {
        start -= 1;
        if (text[start] == '\n') {
            seen += 1;
            if (seen == max) {
                start += 1;
                break;
            }
        }
    }
    return text[start..end];
}

fn runBash(ctx: Context, arena: Allocator, args_json: []const u8) Result {
    const args = parseObject(arena, args_json) orelse return fail(arena, "bash: arguments must be a JSON object", .{});
    const command = stringField(args, "command") orelse return fail(arena, "bash: \"command\" must be a string", .{});
    const timeout = intField(args, "timeout") orelse return fail(arena, "bash: \"timeout\" must be an integer", .{});
    const cwd = stringField(args, "cwd") orelse return fail(arena, "bash: \"cwd\" must be a string", .{});
    if (timeout < 1 or timeout > 600) return fail(arena, "bash: \"timeout\" must be between 1 and 600 seconds", .{});

    const rel = resolveExisting(ctx, arena, cwd) catch |err| return fail(arena, "{s}", .{pathMessage(err)});
    const cwd_abs = std.fs.path.join(arena, &.{ ctx.root, rel }) catch return fail(arena, "bash: out of memory", .{});

    const pipe = os.pipe(ctx.io) catch |err| return fail(arena, "bash: cannot create a pipe: {s}", .{@errorName(err)});
    var child = os.spawn(ctx.io, command, cwd_abs, pipe.write) catch |err| {
        pipe.read.close(ctx.io);
        pipe.write.close(ctx.io);
        return fail(arena, "bash: cannot start bash: {s}", .{ioMessage(err)});
    };
    pipe.write.close(ctx.io);
    defer pipe.read.close(ctx.io);

    const start = Io.Clock.awake.now(ctx.io);
    const timeout_ns: i96 = @as(i96, timeout) * std.time.ns_per_s;

    var tail: Tail = .init(arena);
    var buffer: [64 * 1024]u8 = undefined;
    const Killed = enum { timed_out, aborted };
    var killed: ?Killed = null;
    var at_end = false;

    while (true) {
        // The checks come first so a command that never stops writing cannot
        // outlast an interrupt or the deadline.
        if (ctx.abort.load(.acquire)) {
            killed = .aborted;
            break;
        }
        if (start.untilNow(ctx.io, .awake).nanoseconds >= timeout_ns) {
            killed = .timed_out;
            break;
        }
        const chunk = os.readAvailable(pipe.read, &buffer) catch |err| {
            os.killGroup(@intCast(child.id.?));
            child.kill(ctx.io);
            return fail(arena, "bash: cannot read the output: {s}", .{ioMessage(err)});
        };
        if (chunk) |size| {
            if (size == 0) {
                at_end = true;
                break;
            }
            tail.write(buffer[0..size]);
            continue;
        }
        Io.sleep(ctx.io, .fromMilliseconds(5), .awake) catch {};
    }

    if (killed != null) {
        os.killGroup(@intCast(child.id.?));
        child.kill(ctx.io);
    }

    var exit_code: u32 = 0;
    if (at_end) {
        const term = child.wait(ctx.io) catch |err| return fail(arena, "bash: cannot wait for bash: {s}", .{ioMessage(err)});
        exit_code = switch (term) {
            .exited => |code| code,
            .signal => |signal| 128 + @as(u32, @intCast(@backingInt(signal))),
            else => 1,
        };
    }

    const elapsed_ns: u64 = @intCast(start.untilNow(ctx.io, .awake).nanoseconds);
    const seconds = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;

    const status = if (killed) |how| switch (how) {
        .timed_out => std.fmt.allocPrint(arena, "[timed out after {d}s, killed, elapsed {d:.2}s]", .{ timeout, seconds }) catch "",
        .aborted => std.fmt.allocPrint(arena, "[aborted by user, elapsed {d:.2}s]", .{seconds}) catch "",
    } else std.fmt.allocPrint(arena, "[exit code {d}, elapsed {d:.2}s]", .{ exit_code, seconds }) catch "";

    const output = tail.render(arena);
    const text = if (output.len == 0) status else std.fmt.allocPrint(arena, "{s}\n{s}", .{ output, status }) catch status;

    return .{
        .text = text,
        .display = lastLines(text, 15),
        .is_error = false,
        .elapsed_ns = elapsed_ns,
    };
}

const testing = std.testing;

const io = testing.io;
const gpa = testing.allocator;

const Dir = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    abort: std.atomic.Value(bool) = .init(false),

    fn init() !Dir {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        return .{
            .tmp = tmp,
            .root = try gpa.dupe(u8, buf[0..n]),
        };
    }

    fn deinit(self: *Dir) void {
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn ctx(self: *Dir) Context {
        return .{ .io = io, .root = self.root, .abort = &self.abort };
    }

    fn write(self: *Dir, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try self.tmp.dir.createDirPath(io, parent);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn read(self: *Dir, arena: std.mem.Allocator, path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, path, arena, .limited(1 << 22));
    }

    fn call(self: *Dir, arena: std.mem.Allocator, name: []const u8, args: []const u8) Result {
        return run(self.ctx(), arena, name, args);
    }
};

fn lastLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    var last: []const u8 = "";
    while (it.next()) |line| last = line;
    return last;
}

/// The status line is `PREFIX<seconds>s]` and the seconds parse as a number.
fn expectStatus(text: []const u8, prefix: []const u8) !f64 {
    const last = lastLine(text);
    try testing.expect(std.mem.startsWith(u8, last, prefix));
    try testing.expect(std.mem.endsWith(u8, last, "s]"));
    const number = last[prefix.len .. last.len - 2];
    return std.fmt.parseFloat(f64, number);
}

fn countLines(data: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) count += 1;
    }
    return count;
}

fn setFlagAfter(flag: *std.atomic.Value(bool), ms: u64) void {
    const duration = std.Io.Duration.fromMilliseconds(@intCast(ms));
    std.Io.sleep(io, duration, .awake) catch {};
    flag.store(true, .release);
}

test "read one file prints a header and byte offsets" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("hello.txt", "one\ntwo\nthree\n");

    const result = dir.call(arena, "read", "{\"files\":[{\"path\":\"hello.txt\"}]}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "== hello.txt (lines 1-3 of 3) ==\n" ++
            "1:0| one\n" ++
            "2:4| two\n" ++
            "3:8| three\n",
        result.text,
    );
    try testing.expectEqualStrings("read 1 file(s), 3 lines", result.display);
}

test "read a line range" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "a\nbb\nccc\ndddd\neeeee\n");

    const result = dir.call(arena, "read", "{\"files\":[{\"path\":\"f.txt\",\"start\":2,\"end\":3}]}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "== f.txt (lines 2-3 of 5) ==\n" ++
            "2:2| bb\n" ++
            "3:5| ccc\n",
        result.text,
    );
}

test "read several files in one call" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("x.txt", "alpha\nbeta\n");
    try dir.write("y.txt", "gamma\n");

    const result = dir.call(arena, "read", "{\"files\":[{\"path\":\"x.txt\"},{\"path\":\"y.txt\"}]}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "== x.txt (lines 1-2 of 2) ==\n" ++
            "1:0| alpha\n" ++
            "2:6| beta\n" ++
            "== y.txt (lines 1-1 of 1) ==\n" ++
            "1:0| gamma\n",
        result.text,
    );
    try testing.expectEqualStrings("read 2 file(s), 3 lines", result.display);
}

test "read offsets are byte offsets for multibyte text and a last line without newline" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("u.txt", "h\u{e9}llo\nw\u{f6}rld");

    const result = dir.call(arena, "read", "{\"files\":[{\"path\":\"u.txt\"}]}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "== u.txt (lines 1-2 of 2) ==\n" ++
            "1:0| h\u{e9}llo\n" ++
            "2:7| w\u{f6}rld\n",
        result.text,
    );
}

test "read cap reports the line to continue from" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var content: std.ArrayList(u8) = .empty;
    for (1..2501) |i| {
        try content.appendSlice(arena, try std.fmt.allocPrint(arena, "L{d}\n", .{i}));
    }
    try dir.write("big.txt", content.items);

    const capped = dir.call(arena, "read", "{\"files\":[{\"path\":\"big.txt\"}]}");
    try testing.expect(!capped.is_error);
    try testing.expect(std.mem.startsWith(u8, capped.text, "== big.txt (lines 1-2500 of 2500) ==\n1:0| L1\n"));
    try testing.expect(std.mem.endsWith(u8, capped.text, "[output capped in big.txt; continue with start=2001]\n"));
    try testing.expectEqual(@as(usize, 2000), countLines(capped.text, "| L"));

    const rest = dir.call(arena, "read", "{\"files\":[{\"path\":\"big.txt\",\"start\":2001}]}");
    try testing.expect(!rest.is_error);
    try testing.expect(std.mem.startsWith(u8, rest.text, "== big.txt (lines 2001-2500 of 2500) ==\n"));
    try testing.expect(std.mem.indexOf(u8, rest.text, "[output capped") == null);
    try testing.expectEqual(@as(usize, 500), countLines(rest.text, "| L"));
}

test "read keeps good files when one file is missing" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("good.txt", "ok\n");

    const mixed = dir.call(arena, "read", "{\"files\":[{\"path\":\"missing.txt\"},{\"path\":\"good.txt\"}]}");
    try testing.expect(!mixed.is_error);
    try testing.expect(std.mem.startsWith(u8, mixed.text, "missing.txt: no such file or directory\n"));
    try testing.expect(std.mem.indexOf(u8, mixed.text, "== good.txt (lines 1-1 of 1) ==\n1:0| ok\n") != null);
    try testing.expectEqualStrings("read 1 file(s), 1 lines", mixed.display);

    const only_missing = dir.call(arena, "read", "{\"files\":[{\"path\":\"missing.txt\"}]}");
    try testing.expect(only_missing.is_error);
}

test "read reports a binary file" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("bin.dat", "abc\x00def\n");

    const result = dir.call(arena, "read", "{\"files\":[{\"path\":\"bin.dat\"}]}");
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "bin.dat: binary") != null);
}

test "write creates parent directories and overwrites" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const created = dir.call(arena, "write", "{\"path\":\"a/b/c.txt\",\"content\":\"hi\"}");
    try testing.expect(!created.is_error);
    try testing.expectEqualStrings("wrote 2 bytes to a/b/c.txt", created.text);
    try testing.expectEqualStrings("hi", try dir.read(arena, "a/b/c.txt"));

    const overwritten = dir.call(arena, "write", "{\"path\":\"a/b/c.txt\",\"content\":\"yo\"}");
    try testing.expect(!overwritten.is_error);
    try testing.expectEqualStrings("yo", try dir.read(arena, "a/b/c.txt"));
}

test "edit replaces bytes at a position" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "hello world");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[{\"pos\":6,\"old\":\"world\",\"new\":\"there\"}]}]}",
    );
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("edited f.txt: 1 change(s)", result.text);
    try testing.expectEqualStrings("hello there", try dir.read(arena, "f.txt"));
}

test "edit applies several changes from the original positions" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "abcdef");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[" ++
            "{\"pos\":0,\"old\":\"ab\",\"new\":\"XY\"}," ++
            "{\"pos\":4,\"old\":\"ef\",\"new\":\"Z\"}]}]}",
    );
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("edited f.txt: 2 change(s)", result.text);
    try testing.expectEqualStrings("XYcdZ", try dir.read(arena, "f.txt"));
}

test "edit inserts with an empty old at start, middle and end" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("ins.txt", "abc");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"ins.txt\",\"changes\":[" ++
            "{\"pos\":1,\"old\":\"\",\"new\":\"X\"}," ++
            "{\"pos\":0,\"old\":\"\",\"new\":\"0\"}," ++
            "{\"pos\":3,\"old\":\"\",\"new\":\"Z\"}]}]}",
    );
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("edited ins.txt: 3 change(s)", result.text);
    try testing.expectEqualStrings("0aXbcZ", try dir.read(arena, "ins.txt"));
}

test "edit mismatch reports the found text and writes nothing" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "hello world");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[{\"pos\":6,\"old\":\"there\",\"new\":\"x\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "f.txt") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "change 1") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "does not match") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "\"world\"") != null);
    try testing.expectEqualStrings("hello world", try dir.read(arena, "f.txt"));
}

test "edit rejects overlapping changes" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "abcdef");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[" ++
            "{\"pos\":0,\"old\":\"abc\",\"new\":\"x\"}," ++
            "{\"pos\":1,\"old\":\"bcd\",\"new\":\"y\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "overlap") != null);
    try testing.expectEqualStrings("abcdef", try dir.read(arena, "f.txt"));
}

test "edit rejects two changes at the same position" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "abc");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[" ++
            "{\"pos\":2,\"old\":\"\",\"new\":\"x\"}," ++
            "{\"pos\":2,\"old\":\"\",\"new\":\"y\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "pos 2") != null);
    try testing.expectEqualStrings("abc", try dir.read(arena, "f.txt"));
}

test "edit rejects a position beyond the end of the file" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("f.txt", "abc");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"f.txt\",\"changes\":[{\"pos\":99,\"old\":\"\",\"new\":\"x\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "99") != null);
    try testing.expectEqualStrings("abc", try dir.read(arena, "f.txt"));
}

test "edit writes no file when one file fails" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("a.txt", "aaa");
    try dir.write("b.txt", "bbb");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[" ++
            "{\"path\":\"a.txt\",\"changes\":[{\"pos\":0,\"old\":\"aaa\",\"new\":\"AAA\"}]}," ++
            "{\"path\":\"b.txt\",\"changes\":[{\"pos\":0,\"old\":\"zzz\",\"new\":\"Z\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("aaa", try dir.read(arena, "a.txt"));
    try testing.expectEqualStrings("bbb", try dir.read(arena, "b.txt"));
}

test "edit rejects the same file twice in one call" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("d.txt", "abc");

    const result = dir.call(
        arena,
        "edit",
        "{\"files\":[" ++
            "{\"path\":\"d.txt\",\"changes\":[{\"pos\":0,\"old\":\"a\",\"new\":\"A\"}]}," ++
            "{\"path\":\"d.txt\",\"changes\":[{\"pos\":1,\"old\":\"b\",\"new\":\"B\"}]}]}",
    );
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("abc", try dir.read(arena, "d.txt"));
}

test "bash keeps a tail of one long line without newlines" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(
        arena,
        "bash",
        "{\"command\":\"head -c 200000 /dev/zero | tr '\\\\0' x\",\"cwd\":\".\",\"timeout\":20}",
    );
    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expect(result.text.len > 40 * 1024);
    try testing.expect(std.mem.indexOfScalar(u8, result.text, 'x') != null);
}

test "write refuses a dangling symlink that points outside the root" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.tmp.dir.symLink(io, "../escaped.txt", "dangling", .{});

    const result = dir.call(arena, "write", "{\"path\":\"dangling\",\"content\":\"x\"}");
    try testing.expect(result.is_error);
    try testing.expectError(error.FileNotFound, dir.tmp.parent_dir.access(io, "escaped.txt", .{}));
}

test "paths outside the working directory are rejected" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("../outside.txt", "outside\n");
    try dir.write("inside.txt", "inside\n");
    try dir.tmp.dir.symLink(io, "../outside.txt", "link", .{});

    const parent = dir.call(arena, "read", "{\"files\":[{\"path\":\"../outside.txt\"}]}");
    try testing.expect(parent.is_error);
    try testing.expectEqualStrings("path is outside the working directory", parent.text);

    const absolute = dir.call(arena, "read", "{\"files\":[{\"path\":\"/etc/hosts\"}]}");
    try testing.expect(absolute.is_error);
    try testing.expectEqualStrings("path is outside the working directory", absolute.text);

    const via_link = dir.call(arena, "read", "{\"files\":[{\"path\":\"link\"}]}");
    try testing.expect(via_link.is_error);
    try testing.expectEqualStrings("path is outside the working directory", via_link.text);

    const write_outside = dir.call(arena, "write", "{\"path\":\"../new.txt\",\"content\":\"x\"}");
    try testing.expect(write_outside.is_error);
    try testing.expectEqualStrings("path is outside the working directory", write_outside.text);

    const edit_outside = dir.call(
        arena,
        "edit",
        "{\"files\":[{\"path\":\"../outside.txt\",\"changes\":[{\"pos\":0,\"old\":\"o\",\"new\":\"O\"}]}]}",
    );
    try testing.expect(edit_outside.is_error);
    try testing.expectEqualStrings("path is outside the working directory", edit_outside.text);

    const cwd_outside = dir.call(arena, "bash", "{\"command\":\"pwd\",\"cwd\":\"..\",\"timeout\":10}");
    try testing.expect(cwd_outside.is_error);
    try testing.expectEqualStrings("path is outside the working directory", cwd_outside.text);
}

test "bash reports a zero exit code" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(arena, "bash", "{\"command\":\"echo hi\",\"cwd\":\".\",\"timeout\":10}");
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.startsWith(u8, result.text, "hi\n[exit code 0, elapsed "));
    try testing.expect(try expectStatus(result.text, "[exit code 0, elapsed ") >= 0);
    try testing.expectEqualStrings(result.text, result.display);
}

test "bash reports a non-zero exit code as a normal result" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(arena, "bash", "{\"command\":\"exit 3\",\"cwd\":\".\",\"timeout\":10}");
    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[exit code 3, elapsed ");
}

test "bash merges stderr into the output" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(
        arena,
        "bash",
        "{\"command\":\"echo out; echo err 1>&2\",\"cwd\":\".\",\"timeout\":10}",
    );
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "out\n") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "err\n") != null);
}

test "bash keeps the tail of a long output" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(
        arena,
        "bash",
        "{\"command\":\"seq 1 3000\",\"cwd\":\".\",\"timeout\":20}",
    );
    try testing.expect(!result.is_error);
    var it = std.mem.splitScalar(u8, result.text, '\n');
    try testing.expectEqualStrings("1001", it.next().?);
    try testing.expect(std.mem.indexOf(u8, result.text, "\n3000\n[exit code 0, elapsed ") != null);
}

test "bash runs in the requested cwd" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try dir.write("sub/keep.txt", "x");

    const result = dir.call(arena, "bash", "{\"command\":\"pwd\",\"cwd\":\"sub\",\"timeout\":10}");
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "/sub\n") != null);
}

test "bash timeout kills the command and reports it" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const started = std.Io.Clock.awake.now(io);
    const result = dir.call(arena, "bash", "{\"command\":\"sleep 30\",\"cwd\":\".\",\"timeout\":1}");
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 2.0);
}

test "bash elapsed time is measured" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(arena, "bash", "{\"command\":\"sleep 0.3\",\"cwd\":\".\",\"timeout\":10}");
    try testing.expect(!result.is_error);
    const elapsed = try expectStatus(result.text, "[exit code 0, elapsed ");
    try testing.expect(elapsed >= 0.25);
    try testing.expect(elapsed <= 2.0);

    const measured = @as(f64, @floatFromInt(result.elapsed_ns.?)) / std.time.ns_per_s;
    try testing.expectApproxEqAbs(elapsed, measured, 0.05);
}

test "bash timeout kills a backgrounded child" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = dir.call(
        arena,
        "bash",
        "{\"command\":\"sleep 30 & echo $! > child.pid; wait\",\"cwd\":\".\",\"timeout\":1}",
    );
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");

    var gone = false;
    for (0..40) |_| {
        const check = dir.call(
            arena,
            "bash",
            "{\"command\":\"kill -0 $(cat child.pid) 2>/dev/null && echo alive || echo gone\",\"cwd\":\".\",\"timeout\":10}",
        );
        if (std.mem.indexOf(u8, check.text, "gone") != null) {
            gone = true;
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    }
    try testing.expect(gone);
}

test "bash interrupt stops the command within a second" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const flag = try gpa.create(std.atomic.Value(bool));
    defer gpa.destroy(flag);
    flag.* = .init(false);
    const thread = try std.Thread.spawn(.{}, setFlagAfter, .{ flag, 300 });
    defer thread.join();

    const ctx = Context{ .io = io, .root = dir.root, .abort = flag };
    const started = std.Io.Clock.awake.now(io);
    const result = run(ctx, arena, "bash", "{\"command\":\"sleep 30\",\"cwd\":\".\",\"timeout\":60}");
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[aborted by user, elapsed ");
    try testing.expect(wall < 1.0);
}

test "bash timeout holds while the output never stops" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const started = std.Io.Clock.awake.now(io);
    const result = dir.call(arena, "bash", "{\"command\":\"yes\",\"cwd\":\".\",\"timeout\":1}");
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[timed out after 1s, killed, elapsed ");
    try testing.expect(wall < 2.0);
}

test "bash interrupt holds while the output never stops" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const flag = try gpa.create(std.atomic.Value(bool));
    defer gpa.destroy(flag);
    flag.* = .init(false);
    const thread = try std.Thread.spawn(.{}, setFlagAfter, .{ flag, 300 });
    defer thread.join();

    const ctx = Context{ .io = io, .root = dir.root, .abort = flag };
    const started = std.Io.Clock.awake.now(io);
    const result = run(ctx, arena, "bash", "{\"command\":\"yes\",\"cwd\":\".\",\"timeout\":60}");
    const wall: f64 = @as(f64, @floatFromInt(started.untilNow(io, .awake).nanoseconds)) / std.time.ns_per_s;

    try testing.expect(!result.is_error);
    _ = try expectStatus(result.text, "[aborted by user, elapsed ");
    try testing.expect(wall < 1.0);
}

test "bad calls are error results" {
    var dir = try Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(dir.call(arena, "nope", "{}").is_error);
    try testing.expect(dir.call(arena, "read", "{").is_error);
    try testing.expect(dir.call(arena, "read", "{}").is_error);
    try testing.expect(dir.call(arena, "read", "{\"files\":\"x\"}").is_error);
    try testing.expect(dir.call(arena, "write", "{\"path\":\"a.txt\"}").is_error);
    try testing.expect(dir.call(arena, "write", "{\"path\":5,\"content\":\"x\"}").is_error);
    try testing.expect(dir.call(arena, "edit", "{\"files\":[{\"path\":\"a.txt\",\"changes\":[{\"pos\":\"0\",\"old\":\"\",\"new\":\"\"}]}]}").is_error);
    try testing.expect(dir.call(arena, "bash", "{\"command\":\"true\",\"timeout\":\"10\",\"cwd\":\".\"}").is_error);
    try testing.expect(dir.call(arena, "bash", "{\"command\":\"true\",\"timeout\":0,\"cwd\":\".\"}").is_error);
}

test "tool definitions describe the tools" {
    try testing.expectEqual(@as(usize, 4), definitions.len);
    const names = [_][]const u8{ "read", "write", "edit", "bash" };
    for (definitions, names) |definition, name| {
        try testing.expectEqualStrings(name, definition.name);
        try testing.expect(definition.description.len > 0);
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, definition.parameters_json, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value == .object);
    }
}
