//! The directories that hold the journals of each working directory's sessions, and
//! the listing of the sessions in them.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const paths = @import("../base/paths.zig");
const Journal = @import("Journal.zig");
const journal_search = @import("search.zig");

/// The directory that holds the session directories of all working directories.
pub fn root(arena: Allocator, env: *const std.process.Environ.Map) error{ OutOfMemory, NoHome }![]const u8 {
    return Io.Dir.path.join(arena, &.{ try paths.stateDir(arena, env), "sessions" });
}

const max_name_bytes = 255;

const hash_name_len = 16;

fn readableName(buffer: *[max_name_bytes]u8, path: []const u8) []const u8 {
    var len: usize = 0;
    var replaced_run = false;
    for (path) |char| {
        const kept = std.ascii.isAlphanumeric(char) or char == '_' or char == '.' or char == '-';
        if (!kept and replaced_run) continue;
        replaced_run = !kept;
        if (len == buffer.len) break;
        buffer[len] = if (kept) char else '-';
        len += 1;
    }
    return buffer[0..len];
}

fn hashedName(path: []const u8) [hash_name_len]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &digest, .{});
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}

fn dirName(io: Io, buffer: *[max_name_bytes]u8, root_path: []const u8, path: []const u8) ![]const u8 {
    const cwd: Io.Dir = .cwd();
    const readable = readableName(buffer, path);
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var owner_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const fits = readable.len < max_name_bytes;
    var unowned = false;
    if (fits) {
        const owner_path = try std.mem.print(&path_buffer, "{s}{c}{s}{c}path", .{
            root_path,
            Io.Dir.path.sep,
            readable,
            Io.Dir.path.sep,
        });
        const owner = cwd.readFile(io, owner_path, &owner_buffer) catch |err| switch (err) {
            error.FileNotFound => return readable,
            else => return err,
        };
        if (std.mem.eql(u8, owner, path)) return readable;
        unowned = owner.len == 0;
    }
    const kept = @min(readable.len, max_name_bytes - hash_name_len - 1);
    buffer[kept] = '-';
    buffer[kept + 1 ..][0..hash_name_len].* = hashedName(path);
    const hashed = buffer[0 .. kept + 1 + hash_name_len];
    if (unowned) {
        const hashed_path = try std.mem.print(&path_buffer, "{s}{c}{s}", .{ root_path, Io.Dir.path.sep, hashed });
        cwd.access(io, hashed_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return readableName(buffer, path),
            else => return err,
        };
    }
    return hashed;
}

pub fn openDir(io: Io, root_path: []const u8, cwd: []const u8) !Io.Dir {
    var real_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try Io.Dir.cwd().realPathFile(io, cwd, &real_buffer)];
    var name_buffer: [max_name_bytes]u8 = undefined;
    const name = try dirName(io, &name_buffer, root_path, real);
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "{s}{c}{s}", .{ root_path, Io.Dir.path.sep, name });
    _ = try Io.Dir.cwd().createDirPathStatus(io, path, Journal.private_dir);
    const dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    errdefer dir.close(io);
    try writePath(io, dir, real);
    return dir;
}

const max_path_writes = 10;

/// Writes the working directory's path `real` to the file "path" in `dir`,
/// unless the file holds it already. macOS can report FileNotFound when other
/// processes change `dir` at the same time, so it tries again up to
/// `max_path_writes` times.
fn writePath(io: Io, dir: Io.Dir, real: []const u8) !void {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    if (dir.readFile(io, "path", &buffer)) |written| {
        if (std.mem.eql(u8, written, real)) return;
    } else |err| if (err != error.FileNotFound) return err;
    var writes: usize = 1;
    while (true) : (writes += 1) {
        return replacePath(io, dir, real) catch |err| {
            if (err != error.FileNotFound or writes == max_path_writes) return err;
            continue;
        };
    }
}

fn replacePath(io: Io, dir: Io.Dir, real: []const u8) !void {
    var file = try dir.createFileAtomic(io, "path", .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, real);
    try file.file.sync(io);
    try file.replace(io);
}

pub fn openDirExisting(io: Io, root_path: []const u8, cwd: []const u8) !Io.Dir {
    if (try openNamed(io, root_path, cwd)) |dir| return dir;
    var real_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try Io.Dir.cwd().realPathFile(io, cwd, &real_buffer)];
    return try openNamed(io, root_path, real) orelse error.FileNotFound;
}

fn openNamed(io: Io, root_path: []const u8, path: []const u8) !?Io.Dir {
    var name_buffer: [max_name_bytes]u8 = undefined;
    const name = try dirName(io, &name_buffer, root_path, path);
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const full = try std.mem.print(&path_buffer, "{s}{c}{s}", .{ root_path, Io.Dir.path.sep, name });
    return Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

const SessionReader = struct {
    file: Io.File.Reader,
    decompress: std.compress.flate.Decompress,
    window: []u8,

    fn init(self: *SessionReader, gpa: Allocator, io: Io, file: Io.File, name: []const u8, buffer: []u8) !void {
        self.file = file.reader(io, buffer);
        self.window = &.{};
        if (!std.mem.endsWith(u8, name, ".gz")) return;
        self.window = try gpa.alloc(u8, std.compress.flate.max_window_len);
        self.decompress = .init(&self.file.interface, .gzip, self.window);
    }

    fn deinit(self: *SessionReader, gpa: Allocator) void {
        gpa.free(self.window);
        self.* = undefined;
    }

    fn interface(self: *SessionReader) *Io.Reader {
        return if (self.window.len > 0) &self.decompress.reader else &self.file.interface;
    }
};

/// The id of the session file `name`, or null when `name` is not a session file.
fn sessionId(name: []const u8) ?[]const u8 {
    if (name.len == Journal.id_len + Journal.extension.len and std.mem.endsWith(u8, name, Journal.extension) or
        name.len == Journal.id_len + Journal.compressed_extension.len and
            std.mem.endsWith(u8, name, Journal.compressed_extension))
    {
        return name[0..Journal.id_len];
    }
    return null;
}

/// Whether `name` is a compressed session file that a plain file of the same
/// session replaces.
fn replaced(io: Io, dir: Io.Dir, name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".gz")) return false;
    _ = dir.statFile(io, name[0 .. name.len - ".gz".len], .{}) catch return false;
    return true;
}

/// Metadata for one saved session returned by `list`.
pub const Summary = struct {
    id: []const u8,
    cwd: []const u8,
    /// Last modification time in Unix milliseconds.
    mtime_ms: i64,
    /// Latest session title, or empty when unset.
    title: []const u8 = "",
    /// First user prompt, collapsed to a short single line.
    preview: []const u8,
    /// Latest persisted session vars encoded as a JSON object, or empty when none.
    vars: []const u8 = "",
    /// True if an exclusive lock is currently held on the file.
    locked: bool,

    pub fn deinit(self: Summary, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.cwd);
        gpa.free(self.title);
        gpa.free(self.preview);
        if (self.vars.len > 0) gpa.free(self.vars);
    }

    fn dupe(self: Summary, gpa: Allocator) Allocator.Error!Summary {
        const id = try gpa.dupe(u8, self.id);
        errdefer gpa.free(id);
        const cwd = try gpa.dupe(u8, self.cwd);
        errdefer gpa.free(cwd);
        const title = try gpa.dupe(u8, self.title);
        errdefer gpa.free(title);
        const preview = try gpa.dupe(u8, self.preview);
        errdefer gpa.free(preview);
        const vars: []u8 = if (self.vars.len > 0) try gpa.dupe(u8, self.vars) else &.{};
        return .{
            .id = id,
            .cwd = cwd,
            .mtime_ms = self.mtime_ms,
            .title = title,
            .preview = preview,
            .vars = vars,
            .locked = self.locked,
        };
    }
};

/// Caches parsed session summaries across repeated `listWithOptions` calls,
/// keyed by directory and filename and validated against file stat metadata.
pub const SummaryCache = struct {
    entries: std.StringHashMapUnmanaged(Cached) = .empty,
    generation: u64 = 0,
    scans: usize = 0,

    const Cached = struct {
        inode: Io.File.INode,
        size: u64,
        mtime_ns: i96,
        dir_cwd: []u8,
        summary: ?Summary,
        generation: u64,

        fn deinit(self: Cached, gpa: Allocator) void {
            gpa.free(self.dir_cwd);
            if (self.summary) |item| item.deinit(gpa);
        }
    };

    pub fn deinit(self: *SummaryCache, gpa: Allocator) void {
        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            entry.value_ptr.deinit(gpa);
        }
        self.entries.deinit(gpa);
        self.* = undefined;
    }

    fn put(
        self: *SummaryCache,
        gpa: Allocator,
        key: []const u8,
        stat: Io.File.Stat,
        dir_cwd: []const u8,
        summary: ?Summary,
        generation: u64,
    ) Allocator.Error!void {
        const cwd_copy = try gpa.dupe(u8, dir_cwd);
        errdefer gpa.free(cwd_copy);
        const summary_copy: ?Summary = if (summary) |item| try item.dupe(gpa) else null;
        errdefer if (summary_copy) |item| item.deinit(gpa);

        const next: Cached = .{
            .inode = stat.inode,
            .size = stat.size,
            .mtime_ns = stat.mtime.nanoseconds,
            .dir_cwd = cwd_copy,
            .summary = summary_copy,
            .generation = generation,
        };
        if (self.entries.getPtr(key)) |existing| {
            existing.deinit(gpa);
            existing.* = next;
            return;
        }
        const owned_key = try gpa.dupe(u8, key);
        errdefer gpa.free(owned_key);
        try self.entries.putNoClobber(gpa, owned_key, next);
    }

    fn pruneStale(self: *SummaryCache, gpa: Allocator, generation: u64) void {
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(gpa);
        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.generation != generation) {
                stale.append(gpa, entry.key_ptr.*) catch return;
            }
        }
        for (stale.items) |key| {
            if (self.entries.fetchRemove(key)) |removed| {
                gpa.free(removed.key);
                removed.value.deinit(gpa);
            }
        }
    }
};

/// Options for `listWithOptions`.
pub const ListOptions = struct {
    cache: ?*SummaryCache = null,
    skip_ids: ?*const std.StringHashMapUnmanaged(void) = null,
    skipped_mtimes: ?*std.StringHashMapUnmanaged(i64) = null,
    skipped_mtimes_alloc: ?Allocator = null,
};

pub fn freeSummaries(gpa: Allocator, summaries: []const Summary) void {
    for (summaries) |item| item.deinit(gpa);
    gpa.free(summaries);
}

const max_preview_bytes = 120;
const max_preview_line = 64 * 1024;

/// Reports whether `id` is a valid single-component session identifier.
pub fn validSessionId(id: []const u8) bool {
    if (id.len == 0 or std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    if (std.mem.findAny(u8, id, "/\\") != null) return false;
    return true;
}

/// Finds the saved session `id` across all session directories under `root_path`
/// and returns its working directory, or null if no saved session matches.
pub fn findSessionCwd(arena: Allocator, io: Io, root_path: []const u8, id: []const u8) !?[]const u8 {
    if (!validSessionId(id)) return null;
    const root_dir = Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer root_dir.close(io);

    const plain = try arena.print("{s}" ++ Journal.extension, .{id});
    const compressed = try arena.print("{s}" ++ Journal.compressed_extension, .{id});
    var entries = root_dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const sub = root_dir.openDir(io, entry.name, .{}) catch continue;
        defer sub.close(io);
        const filename = for ([_][]const u8{ plain, compressed }) |name| {
            _ = sub.statFile(io, name, .{}) catch continue;
            break name;
        } else continue;
        if (sub.readFileAlloc(io, "path", arena, .limited(Io.Dir.max_path_bytes))) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) return trimmed;
        } else |_| {}
        const header = readHeader(arena, io, sub, filename) orelse continue;
        if (header.cwd.len > 0) return header.cwd;
    }
    return null;
}

/// The header of the session file `name` in `dir`, or null when it cannot be read.
fn readHeader(arena: Allocator, io: Io, dir: Io.Dir, name: []const u8) ?Journal.Header {
    const file = dir.openFile(io, name, .{}) catch return null;
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader: SessionReader = undefined;
    reader.init(arena, io, file, name, &buffer) catch return null;
    defer reader.deinit(arena);
    var line: Io.Writer.Allocating = .init(arena);
    _ = reader.interface().streamDelimiterLimit(&line.writer, '\n', .limited(max_preview_line)) catch return null;
    const header = Journal.parseLine(Journal.Header, arena, line.written()) catch return null;
    Journal.checkHeader(header) catch return null;
    return header;
}

pub fn dirExists(io: Io, path: []const u8) bool {
    if (path.len == 0) return false;
    const dir = Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

pub fn nearestExistingDir(io: Io, path: []const u8) ?[]const u8 {
    var cur: []const u8 = path;
    while (cur.len > 0) {
        if (dirExists(io, cur)) return cur;
        const parent = Io.Dir.path.dirname(cur) orelse return null;
        if (parent.len == cur.len) return null;
        cur = parent;
    }
    return null;
}

pub fn resolveResumeCwd(
    arena: Allocator,
    io: Io,
    root_path: ?[]const u8,
    sid: []const u8,
    saved_cwd: []const u8,
    fallback_cwd: ?[]const u8,
) Allocator.Error!?[]const u8 {
    if (saved_cwd.len > 0 and dirExists(io, saved_cwd)) return saved_cwd;
    if (root_path) |sessions_root| {
        if (try lastRecordedCwd(arena, io, sessions_root, sid)) |recorded| {
            if (dirExists(io, recorded)) return recorded;
        }
    }
    if (fallback_cwd) |fallback| {
        if (fallback.len > 0 and dirExists(io, fallback)) return fallback;
    }
    if (saved_cwd.len > 0) {
        if (nearestExistingDir(io, saved_cwd)) |ancestor| return ancestor;
    }
    return null;
}

fn lastRecordedCwd(arena: Allocator, io: Io, root_path: []const u8, sid: []const u8) Allocator.Error!?[]const u8 {
    if (!validSessionId(sid)) return null;
    const root_dir = Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch return null;
    defer root_dir.close(io);

    const plain = try arena.print("{s}" ++ Journal.extension, .{sid});
    const compressed = try arena.print("{s}" ++ Journal.compressed_extension, .{sid});
    var entries = root_dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const sub = root_dir.openDir(io, entry.name, .{}) catch continue;
        defer sub.close(io);
        const filename = for ([_][]const u8{ plain, compressed }) |name| {
            _ = sub.statFile(io, name, .{}) catch continue;
            break name;
        } else continue;
        return scanLastCwd(arena, io, sub, filename);
    }
    return null;
}

const scan_read_buf_bytes = 64 * 1024;

fn scanLastCwd(arena: Allocator, io: Io, dir: Io.Dir, name: []const u8) Allocator.Error!?[]const u8 {
    const file = dir.openFile(io, name, .{ .mode = .read_only }) catch return null;
    defer file.close(io);
    const read_buf = try arena.alloc(u8, scan_read_buf_bytes);
    var reader: SessionReader = undefined;
    reader.init(arena, io, file, name, read_buf) catch return null;
    defer reader.deinit(arena);
    var line: Io.Writer.Allocating = .init(arena);
    var last: ?[]const u8 = null;
    for (0..200_000) |_| {
        line.clearRetainingCapacity();
        const complete = blk: {
            _ = reader.interface().streamDelimiterLimit(
                &line.writer,
                '\n',
                .limited(max_preview_line),
            ) catch |err| switch (err) {
                error.StreamTooLong => break :blk false,
                error.ReadFailed => break,
                error.WriteFailed => return error.OutOfMemory,
            };
            break :blk true;
        };
        if (complete) {
            _ = reader.interface().takeByte() catch break;
        } else {
            _ = reader.interface().discardDelimiterInclusive('\n') catch break;
            continue;
        }
        const kind = Journal.recordType(line.written()) orelse continue;
        if (!std.mem.eql(u8, kind, "cwd")) continue;
        if (Journal.parseLine(struct { cwd: []const u8 }, arena, line.written())) |parsed| {
            if (parsed.cwd.len > 0) last = try arena.dupe(u8, parsed.cwd);
        } else |_| {}
    }
    return last;
}

pub const MoveError = error{ NotFound, WouldBlock, AccessDenied, Unexpected, OutOfMemory };

pub fn moveSession(
    arena: Allocator,
    io: Io,
    root_path: []const u8,
    sid: []const u8,
    target_dir: Io.Dir,
) MoveError!?[]const u8 {
    if (!validSessionId(sid)) return error.NotFound;
    var root_dir = Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.NotFound,
        error.AccessDenied => return error.AccessDenied,
        else => return error.Unexpected,
    };
    defer root_dir.close(io);

    const target_stat = target_dir.stat(io) catch return error.Unexpected;
    var name_buf: [Journal.id_len + Journal.compressed_extension.len]u8 = undefined;
    const compressed = std.mem.print(&name_buf, "{s}" ++ Journal.compressed_extension, .{sid}) catch
        return error.NotFound;
    const plain = compressed[0 .. compressed.len - ".gz".len];

    var entries = root_dir.iterate();
    while (entries.next(io) catch return error.Unexpected) |entry| {
        if (entry.kind != .directory) continue;
        var sub = root_dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
        defer sub.close(io);

        const matched_name: ?[]const u8 = for ([_][]const u8{ plain, compressed }) |filename| {
            _ = sub.statFile(io, filename, .{}) catch continue;
            break filename;
        } else null;
        const filename = matched_name orelse continue;

        const sub_stat = sub.stat(io) catch continue;
        if (sub_stat.inode == target_stat.inode) return null;

        const locked_file = sub.openFile(io, filename, .{
            .mode = .read_write,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            error.WouldBlock => return error.WouldBlock,
            error.AccessDenied => return error.AccessDenied,
            else => return error.Unexpected,
        };
        defer locked_file.close(io);

        var old_cwd: []const u8 = "";
        if (sub.readFileAlloc(io, "path", arena, .limited(Io.Dir.max_path_bytes))) |raw| {
            old_cwd = std.mem.trim(u8, raw, " \t\r\n");
        } else |_| {}
        if (old_cwd.len == 0) {
            if (readHeader(arena, io, sub, filename)) |header| old_cwd = header.cwd;
        }

        var moved_plain = false;
        var moved_compressed = false;
        errdefer {
            if (moved_compressed) target_dir.rename(compressed, sub, compressed, io) catch {};
            if (moved_plain) target_dir.rename(plain, sub, plain, io) catch {};
        }

        if (sub.rename(plain, target_dir, plain, io)) |_| {
            moved_plain = true;
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.AccessDenied => return error.AccessDenied,
            else => return error.Unexpected,
        }
        if (sub.rename(compressed, target_dir, compressed, io)) |_| {
            moved_compressed = true;
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.AccessDenied => return error.AccessDenied,
            else => return error.Unexpected,
        }
        sub.rename(sid, target_dir, sid, io) catch |err| switch (err) {
            error.FileNotFound => {},
            error.AccessDenied => return error.AccessDenied,
            else => return error.Unexpected,
        };

        if (old_cwd.len > 0 and !dirExists(io, old_cwd)) {
            pruneEmptyDir(io, root_dir, sub, entry.name);
        }
        return old_cwd;
    }
    return error.NotFound;
}

fn pruneEmptyDir(io: Io, root_dir: Io.Dir, sub: Io.Dir, name: []const u8) void {
    var iter = sub.iterate();
    while (iter.next(io) catch return) |entry| {
        if (!std.mem.eql(u8, entry.name, "path")) return;
    }
    sub.deleteFile(io, "path") catch return;
    root_dir.deleteDir(io, name) catch return;
}

pub const DeleteError = error{ NotFound, Busy, AccessDenied, Unexpected };

/// Permanently removes the saved journal and companion directory for `sid`.
/// Returns `error.Busy` if a core holds the journal lock, or `error.NotFound`
/// if no saved journal matches `sid`.
pub fn deleteSession(io: Io, root_path: []const u8, sid: []const u8) DeleteError!void {
    if (!validSessionId(sid)) return error.NotFound;
    var root_dir = Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.NotFound,
        error.AccessDenied => return error.AccessDenied,
        else => return error.Unexpected,
    };
    defer root_dir.close(io);

    var name_buf: [Journal.id_len + Journal.compressed_extension.len]u8 = undefined;
    const compressed = std.mem.print(&name_buf, "{s}" ++ Journal.compressed_extension, .{sid}) catch
        return error.NotFound;
    const plain = compressed[0 .. compressed.len - ".gz".len];

    var entries = root_dir.iterate();
    while (entries.next(io) catch return error.Unexpected) |entry| {
        if (entry.kind != .directory) continue;
        var sub = root_dir.openDir(io, entry.name, .{}) catch continue;
        defer sub.close(io);

        const file = for ([_][]const u8{ plain, compressed }) |filename| {
            break sub.openFile(io, filename, .{
                .mode = .read_write,
                .lock = .exclusive,
                .lock_nonblocking = true,
            }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                error.WouldBlock => return error.Busy,
                error.AccessDenied => return error.AccessDenied,
                else => return error.Unexpected,
            };
        } else continue;
        defer file.close(io);

        for ([_][]const u8{ plain, compressed }) |filename| sub.deleteFile(io, filename) catch |err| switch (err) {
            error.FileNotFound => {},
            error.AccessDenied => return error.AccessDenied,
            else => return error.Unexpected,
        };
        sub.deleteTree(io, sid) catch |err| switch (err) {
            error.AccessDenied => return error.AccessDenied,
            else => return error.Unexpected,
        };
        return;
    }
    return error.NotFound;
}

pub const SearchMatch = struct {
    id: []const u8,
    snippet: []const u8,
};

const max_search_terms = 16;
const max_search_line = 64 * 1024 * 1024;
const max_snippet_bytes = 120;

/// Searches saved session journals under `root_path` for whitespace-separated
/// case-insensitive terms in `query`, returning up to `max_results` matches
/// sorted newest first by session ID. The matches are in `arena`.
pub fn search(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    root_path: []const u8,
    query: []const u8,
    max_results: usize,
) ![]SearchMatch {
    if (max_results == 0) return &.{};

    var terms_buf: [max_search_terms][]const u8 = undefined;
    var term_count: usize = 0;
    var tok = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (tok.next()) |word| {
        if (term_count >= max_search_terms) break;
        terms_buf[term_count] = word;
        term_count += 1;
    }
    if (term_count == 0) return &.{};
    const terms = terms_buf[0..term_count];

    const root_dir = Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => return err,
    };
    defer root_dir.close(io);

    var results: std.ArrayList(SearchMatch) = .empty;
    var cwd_entries = root_dir.iterate();
    while (try cwd_entries.next(io)) |cwd_entry| {
        if (cwd_entry.kind != .directory) continue;
        const sub = root_dir.openDir(io, cwd_entry.name, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        var entries = sub.iterate();
        while (try entries.next(io)) |entry| {
            const session = sessionId(entry.name) orelse continue;
            if (replaced(io, sub, entry.name)) continue;
            if (try searchFile(gpa, arena, io, sub, entry.name, terms)) |snippet| {
                const id = try arena.dupe(u8, session);
                try results.append(arena, .{ .id = id, .snippet = snippet });
            }
        }
    }

    std.sort.heap(SearchMatch, results.items, {}, searchMatchNewer);
    return results.items[0..@min(results.items.len, max_results)];
}

fn searchMatchNewer(_: void, a: SearchMatch, b: SearchMatch) bool {
    return std.mem.order(u8, a.id, b.id) == .gt;
}

fn searchFile(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    terms: []const []const u8,
) Allocator.Error!?[]const u8 {
    const file = dir.openFile(io, name, .{ .mode = .read_only }) catch return null;
    defer file.close(io);

    var read_buf: [8192]u8 = undefined;
    var session_reader: SessionReader = undefined;
    try session_reader.init(gpa, io, file, name, &read_buf);
    defer session_reader.deinit(gpa);
    const reader = session_reader.interface();
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    var hidden: HiddenCalls = .{ .arena = .init(gpa) };
    defer hidden.arena.deinit();

    const all_mask: u16 = @intCast((@as(u32, 1) << @intCast(terms.len)) - 1);
    var matched_mask: u16 = 0;
    var best_snippet: ?[]const u8 = null;
    var best_priority: u8 = 0;
    const escaped = try arena.alloc([]const u8, terms.len);
    for (escaped, terms) |*slot, term| slot.* = try journal_search.escapedText(arena, term);

    var eof = false;
    while (!eof) {
        line.clearRetainingCapacity();
        _ = reader.streamDelimiterLimit(&line.writer, '\n', .limited(max_search_line)) catch |err| switch (err) {
            error.StreamTooLong => {
                _ = reader.discardDelimiterInclusive('\n') catch break;
                continue;
            },
            error.WriteFailed => return error.OutOfMemory,
            else => break,
        };
        _ = reader.takeByte() catch {
            eof = true;
        };
        const raw = line.written();
        try hidden.note(raw);
        if (!hasAnyTerm(raw, terms) and !hasAnyTerm(raw, escaped)) continue;
        const kind = Journal.recordType(raw) orelse continue;
        const tag = std.meta.stringToEnum(std.meta.Tag(Journal.Record), kind) orelse continue;
        if (!journal_search.hasText(tag) and tag != .title) continue;

        _ = scratch_state.reset(.retain_capacity);
        const scratch = scratch_state.allocator();
        const record = Journal.parseRecord(scratch, tag, raw) catch continue;
        const entries: []const journal_search.Entry = switch (record) {
            .title => |title| &.{.{ .kind = .user_message, .texts = .{ title.title, "" } }},
            else => try journal_search.transcriptEntries(scratch, &record),
        };
        for (entries) |entry| for (entry.texts) |text| {
            if (entry.kind == .tool_result and hidden.ids.contains(entry.call_id)) continue;
            var first_hit: ?usize = null;
            var text_mask: u16 = 0;
            for (terms, 0..) |term, i| {
                const position = findIgnoreCase(text, term) orelse continue;
                text_mask |= @as(u16, 1) << @intCast(i);
                if (first_hit == null) first_hit = position;
            }
            const position = first_hit orelse continue;
            matched_mask |= text_mask;

            const spoken: u8 = switch (entry.kind) {
                .user_message, .reply, .post => 2,
                .thinking, .tool_call, .tool_result, .compaction => 1,
            };
            const priority = spoken + (if (text_mask == all_mask) @as(u8, 2) else 0);
            if (priority > best_priority) {
                best_priority = priority;
                best_snippet = try formatSnippet(arena, text, position);
            }
        };
        if (matched_mask == all_mask and best_priority >= 4) break;
    }

    if (matched_mask != all_mask) return null;
    return best_snippet orelse "";
}

/// The ids of the calls that the transcript does not show.
const HiddenCalls = struct {
    arena: std.heap.ArenaAllocator,
    ids: std.StringHashMapUnmanaged(void) = .empty,

    /// Adds the hidden calls of the record in `line`.
    fn note(self: *HiddenCalls, line: []const u8) Allocator.Error!void {
        if (std.mem.find(u8, line, "\"shown\":false") == null) return;
        const kind = Journal.recordType(line) orelse return;
        const tag = std.meta.stringToEnum(std.meta.Tag(Journal.Record), kind) orelse return;
        if (tag != .assistant and tag != .tool_call) return;
        const arena = self.arena.allocator();
        const record = Journal.parseRecord(arena, tag, line) catch return;
        switch (record) {
            .tool_call => |*call| if (Journal.viewCall(call.shown, "") == null) {
                try self.ids.put(arena, try arena.dupe(u8, call.call_id), {});
            },
            .assistant => |*assistant| for (assistant.calls) |*call| {
                const shown = call.shown orelse continue;
                if (shown == .nothing) try self.ids.put(arena, try arena.dupe(u8, call.id), {});
            },
            else => {},
        }
    }
};

fn hasAnyTerm(haystack: []const u8, terms: []const []const u8) bool {
    for (terms) |term| {
        if (findIgnoreCase(haystack, term) != null) return true;
    }
    return false;
}

pub fn findIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    const first_lo = std.ascii.toLower(needle[0]);
    const first_hi = std.ascii.toUpper(needle[0]);
    const end = haystack.len - needle.len + 1;
    var pos: usize = 0;
    while (pos < end) {
        const hit = if (first_lo == first_hi)
            std.mem.findScalarPos(u8, haystack[0..end], pos, first_lo)
        else
            std.mem.findAnyPos(u8, haystack[0..end], pos, &.{ first_lo, first_hi });
        const i = hit orelse return null;
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
        pos = i + 1;
    }
    return null;
}

fn formatSnippet(arena: Allocator, text: []const u8, match_pos: usize) Allocator.Error![]const u8 {
    var start = match_pos -| 36;
    while (start > 0 and start < text.len and (text[start] & 0xC0) == 0x80) start -= 1;
    if (start > 0) {
        // Snap forward to a whitespace boundary when nearby so we don't cut a word in half.
        var scan = start;
        const limit = @min(match_pos, start + 16);
        while (scan < limit) : (scan += 1) {
            if (std.ascii.isWhitespace(text[scan])) {
                start = scan + 1;
                break;
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    if (start > 0) try out.appendSlice(arena, "…");
    var in_space = false;
    var index = start;
    var clipped_end = false;
    while (index < text.len) {
        const byte = text[index];
        if (std.ascii.isWhitespace(byte)) {
            if (out.items.len > (if (start > 0) @as(usize, 3) else 0)) in_space = true;
            index += 1;
            continue;
        }
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(byte) catch 1;
        const end = @min(index + seq_len, text.len);
        const need = (if (in_space) @as(usize, 1) else 0) + (end - index);
        if (out.items.len + need > max_snippet_bytes) {
            clipped_end = true;
            break;
        }
        if (in_space) {
            try out.append(arena, ' ');
            in_space = false;
        }
        try out.appendSlice(arena, text[index..end]);
        index = end;
    }
    if (clipped_end) try out.appendSlice(arena, "…");
    return out.items;
}

/// Lists non-empty saved sessions under `root_path`, newest first.
/// When `cwd` is non-null, lists only that working directory's sessions.
/// Returns an empty slice when the target directory does not exist.
pub fn list(gpa: Allocator, io: Io, root_path: []const u8, cwd: ?[]const u8) ![]Summary {
    return listWithOptions(gpa, io, root_path, cwd, .{});
}

/// Lists non-empty saved sessions under `root_path`, newest first, reusing
/// `options.cache` for unchanged files and skipping reads for `options.skip_ids`.
pub fn listWithOptions(
    gpa: Allocator,
    io: Io,
    root_path: []const u8,
    cwd: ?[]const u8,
    options: ListOptions,
) ![]Summary {
    var results: std.ArrayList(Summary) = .empty;
    errdefer {
        for (results.items) |item| item.deinit(gpa);
        results.deinit(gpa);
    }
    const read_buf = try gpa.alloc(u8, scan_read_buf_bytes);
    defer gpa.free(read_buf);

    if (options.cache) |cache| cache.generation += 1;

    if (cwd) |working_dir| {
        const dir = openDirExisting(io, root_path, working_dir) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return try results.toOwnedSlice(gpa),
            else => return err,
        };
        defer dir.close(io);
        try scanDir(gpa, io, dir, working_dir, &results, read_buf, options);
    } else {
        const root_dir = Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                if (options.cache) |cache| cache.pruneStale(gpa, cache.generation);
                return try results.toOwnedSlice(gpa);
            },
            else => return err,
        };
        defer root_dir.close(io);
        var entries = root_dir.iterate();
        while (try entries.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const sub = root_dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            try scanDir(gpa, io, sub, entry.name, &results, read_buf, options);
        }
        if (options.cache) |cache| cache.pruneStale(gpa, cache.generation);
    }
    std.sort.heap(Summary, results.items, {}, summaryNewer);
    return results.toOwnedSlice(gpa);
}

fn summaryNewer(_: void, a: Summary, b: Summary) bool {
    if (a.mtime_ms != b.mtime_ms) return a.mtime_ms > b.mtime_ms;
    return std.mem.order(u8, a.id, b.id) == .gt;
}

fn scanDir(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    dir_label: []const u8,
    results: *std.ArrayList(Summary),
    read_buf: []u8,
    options: ListOptions,
) !void {
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_cwd: ?[]const u8 = if (dir.readFile(io, "path", &path_buf)) |raw| blk: {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        break :blk if (trimmed.len > 0) trimmed else null;
    } else |_| null;
    var key_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        const sid = sessionId(entry.name) orelse continue;
        if (replaced(io, dir, entry.name)) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        const cache_key: ?[]const u8 = if (options.cache != null)
            std.mem.print(&key_buf, "{s}\x00{s}", .{ dir_label, entry.name }) catch null
        else
            null;
        if (options.skip_ids) |skip| if (skip.contains(sid)) {
            if (options.cache) |cache| if (cache_key) |key| if (cache.entries.getPtr(key)) |cached| {
                cached.generation = cache.generation;
            };
            if (options.skipped_mtimes) |mtimes| if (options.skipped_mtimes_alloc) |alloc| {
                const mtime_ms: i64 = @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms));
                if (mtimes.getPtr(sid)) |existing| {
                    existing.* = mtime_ms;
                } else {
                    const owned_sid = try alloc.dupe(u8, sid);
                    try mtimes.put(alloc, owned_sid, mtime_ms);
                }
            };
            continue;
        };
        if (options.cache) |cache| if (cache_key) |key| if (cache.entries.getPtr(key)) |cached| {
            if (cached.inode == stat.inode and
                cached.size == stat.size and
                cached.mtime_ns == stat.mtime.nanoseconds and
                std.mem.eql(u8, cached.dir_cwd, dir_cwd orelse ""))
            {
                cached.generation = cache.generation;
                if (cached.summary) |saved| {
                    var copy = try saved.dupe(gpa);
                    copy.locked = isLocked(io, dir, entry.name);
                    results.append(gpa, copy) catch |err| {
                        copy.deinit(gpa);
                        return err;
                    };
                }
                continue;
            }
        };
        const summary = try summarizeFileWithStat(gpa, io, dir, entry.name, stat, dir_cwd, read_buf);
        if (options.cache) |cache| {
            cache.scans += 1;
            if (cache_key) |key| {
                try cache.put(gpa, key, stat, dir_cwd orelse "", summary, cache.generation);
            }
        }
        const found = summary orelse continue;
        results.append(gpa, found) catch |err| {
            found.deinit(gpa);
            return err;
        };
    }
}

fn summarizeFileWithStat(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    stat: Io.File.Stat,
    dir_cwd: ?[]const u8,
    read_buf: []u8,
) Allocator.Error!?Summary {
    const file = dir.openFile(io, name, .{ .mode = .read_only }) catch return null;
    defer file.close(io);

    var session_reader: SessionReader = undefined;
    try session_reader.init(gpa, io, file, name, read_buf);
    defer session_reader.deinit(gpa);
    const reader = session_reader.interface();
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();

    _ = reader.streamDelimiterLimit(&line.writer, '\n', .limited(max_preview_line)) catch return null;
    _ = reader.takeByte() catch return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const header_line = try arena_state.allocator().dupe(u8, line.written());
    const header = Journal.parseLine(Journal.Header, arena_state.allocator(), header_line) catch return null;
    Journal.checkHeader(header) catch return null;
    if (!std.mem.eql(u8, header.id, name[0..Journal.id_len])) return null;

    var has_message = false;
    var title: []u8 = &.{};
    errdefer gpa.free(title);
    var preview: []u8 = &.{};
    errdefer gpa.free(preview);
    var sealed_vars: []u8 = &.{};
    errdefer if (sealed_vars.len > 0) gpa.free(sealed_vars);
    var var_map: Journal.VarMap = .empty;
    defer Journal.deinitVarMap(gpa, &var_map);

    const compressed = std.mem.endsWith(u8, name, ".gz");
    if (compressed) {
        if (header.sealed) |sealed| {
            has_message = sealed.has_message;
            if (sealed.title) |text| title = try gpa.dupe(u8, text);
            if (sealed.preview) |text| preview = try gpa.dupe(u8, text);
            if (sealed.vars) |v| if (v.text.len > 0) {
                sealed_vars = try gpa.dupe(u8, v.text);
            };
        }
    }
    const max_scan_lines: usize = if (compressed and header.sealed != null) 0 else 100_000;
    for (0..max_scan_lines) |_| {
        line.clearRetainingCapacity();
        const complete = blk: {
            _ = reader.streamDelimiterLimit(
                &line.writer,
                '\n',
                .limited(max_preview_line),
            ) catch |err| switch (err) {
                error.StreamTooLong => break :blk false,
                error.ReadFailed => break,
                error.WriteFailed => return error.OutOfMemory,
            };
            break :blk true;
        };
        if (complete) {
            _ = reader.takeByte() catch break;
        } else {
            _ = reader.discardDelimiterInclusive('\n') catch break;
        }
        const kind = Journal.recordType(line.written()) orelse continue;
        if (std.mem.eql(u8, kind, "user")) {
            has_message = true;
            if (preview.len == 0) {
                var msg_arena: std.heap.ArenaAllocator = .init(gpa);
                defer msg_arena.deinit();
                const user_text: ?[]const u8 = if (complete)
                    if (Journal.parseLine(struct { text: []const u8 }, msg_arena.allocator(), line.written())) |parsed|
                        parsed.text
                    else |_|
                        null
                else
                    extractJsonStringField(msg_arena.allocator(), line.written(), "\"text\":") catch null;
                if (user_text) |t| preview = try formatPreview(gpa, t);
            }
        } else if (std.mem.eql(u8, kind, "assistant")) {
            has_message = true;
        } else if (std.mem.eql(u8, kind, "title") and complete) {
            var title_arena: std.heap.ArenaAllocator = .init(gpa);
            defer title_arena.deinit();
            if (Journal.parseLine(struct { title: []const u8 }, title_arena.allocator(), line.written())) |parsed| {
                const next: []u8 = if (parsed.title.len > 0) try gpa.dupe(u8, parsed.title) else &.{};
                gpa.free(title);
                title = next;
            } else |_| {}
        } else if (std.mem.eql(u8, kind, "var") and complete) {
            var var_arena: std.heap.ArenaAllocator = .init(gpa);
            defer var_arena.deinit();
            if (Journal.parseLine(Journal.Var, var_arena.allocator(), line.written())) |parsed| {
                if (parsed.scope == .session) {
                    try Journal.putVarEntry(gpa, &var_map, parsed.name, parsed.value.text);
                }
            } else |_| {}
        }
    }

    if (!has_message) {
        gpa.free(title);
        gpa.free(preview);
        if (sealed_vars.len > 0) gpa.free(sealed_vars);
        return null;
    }

    const vars_json: []u8 = if (sealed_vars.len > 0)
        sealed_vars
    else
        try Journal.serializeVarMap(gpa, &var_map);
    errdefer if (sealed_vars.len == 0 and vars_json.len > 0) gpa.free(vars_json);

    const id_copy = try gpa.dupe(u8, header.id);
    errdefer gpa.free(id_copy);
    const cwd_copy = try gpa.dupe(u8, dir_cwd orelse header.cwd);
    errdefer gpa.free(cwd_copy);

    return .{
        .id = id_copy,
        .cwd = cwd_copy,
        .mtime_ms = @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms)),
        .title = title,
        .preview = preview,
        .vars = vars_json,
        .locked = isLocked(io, dir, name),
    };
}

/// Extracts and JSON-unescapes a string field from a possibly truncated JSON
/// line (such as a `user` record truncated inside its trailing `images` array).
fn extractJsonStringField(arena: Allocator, raw: []const u8, key: []const u8) ![]const u8 {
    const pos = std.mem.find(u8, raw, key) orelse return "";
    const after = raw[pos + key.len ..];
    if (after.len == 0 or after[0] != '"') return "";
    var i: usize = 1;
    while (i < after.len) : (i += 1) {
        if (after[i] == '\\') {
            i += 1;
            continue;
        }
        if (after[i] == '"') {
            return std.json.parseFromSliceLeaky([]const u8, arena, after[0 .. i + 1], .{}) catch "";
        }
    }
    return "";
}

fn isLocked(io: Io, dir: Io.Dir, name: []const u8) bool {
    const file = dir.openFile(io, name, .{ .lock = .shared, .lock_nonblocking = true }) catch |err| {
        return err == error.WouldBlock;
    };
    file.close(io);
    return false;
}

/// Collapses whitespace runs to single spaces, trims edges, and caps at
/// `max_preview_bytes` on a UTF-8 codepoint boundary.
pub fn formatPreview(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var in_space = false;
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (std.ascii.isWhitespace(byte)) {
            if (out.items.len > 0) in_space = true;
            index += 1;
            continue;
        }
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(byte) catch 1;
        const end = @min(index + seq_len, text.len);
        const need = (if (in_space) @as(usize, 1) else 0) + (end - index);
        if (out.items.len + need > max_preview_bytes) break;
        if (in_space) {
            try out.append(gpa, ' ');
            in_space = false;
        }
        try out.appendSlice(gpa, text[index..end]);
        index = end;
    }
    return out.toOwnedSlice(gpa);
}

/// The id of the session in `dir` that was written to last, or null when
/// `dir` has none. Skips a session with no record.
pub fn lastUsed(gpa: Allocator, io: Io, dir: Io.Dir) !?[Journal.id_len]u8 {
    var best: ?[Journal.id_len]u8 = null;
    var best_time: i96 = undefined;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        const id = (sessionId(entry.name) orelse continue)[0..Journal.id_len];
        if (replaced(io, dir, entry.name)) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const time = stat.mtime.nanoseconds;
        // Of two sessions with the same time, the one that started later.
        if (best) |previous| {
            if (time < best_time or (time == best_time and std.mem.order(u8, id, &previous) != .gt)) continue;
        }
        if (std.mem.endsWith(u8, entry.name, ".gz")) {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            // A corrupt compressed session is kept as a candidate so opening reports the damage.
            if (readHeader(arena.allocator(), io, dir, entry.name)) |header| {
                if (header.sealed) |sealed| if (!sealed.has_message) continue;
            }
        } else if (stat.size <= Journal.max_header_len and isEmpty(gpa, io, dir, entry.name)) {
            continue;
        }
        best = id.*;
        best_time = time;
    }
    return best;
}

/// Whether the session file holds only a valid header. A file that is in
/// use, cannot be read, or is not valid is not empty, so that opening it
/// reports the reason.
fn isEmpty(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) bool {
    const file = dir.openFile(io, name, .{ .lock = .shared, .lock_nonblocking = true }) catch return false;
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const text = reader.interface.allocRemaining(gpa, .limited(Journal.max_header_len + 1)) catch return false;
    defer gpa.free(text);
    if (text.len == 0 or text.len > Journal.max_header_len) return false;
    if (std.mem.findScalar(u8, text, '\n') != text.len - 1) return false;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const header = Journal.parseLine(Journal.Header, arena.allocator(), text[0 .. text.len - 1]) catch return false;
    Journal.checkHeader(header) catch return false;
    return true;
}

const testing = std.testing;

/// Sets when the session file `id` was last written, in seconds since 1970.
fn setModified(io: Io, dir: Io.Dir, id: []const u8, seconds: i64) !void {
    var name_buffer: [Journal.id_len + Journal.extension.len]u8 = undefined;
    const name = try std.mem.print(&name_buffer, "{s}" ++ Journal.extension, .{id});
    const file = try dir.openFile(io, name, .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(seconds * std.time.ns_per_s) } });
}

test "the sessions are below XDG_STATE_HOME, or below the home directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.NoHome, root(arena, &env));
    try env.put("HOME", "/home/me");
    try testing.expectEqualStrings("/home/me/.local/state/jig/sessions", try root(arena, &env));
    try env.put("XDG_STATE_HOME", "");
    try testing.expectEqualStrings("/home/me/.local/state/jig/sessions", try root(arena, &env));
    try env.put("XDG_STATE_HOME", "/state");
    try testing.expectEqualStrings("/state/jig/sessions", try root(arena, &env));
}

test "equivalent cwd paths map to same session directory while distinct paths differ" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "other");
    try tmp.dir.symLink(io, "work", "link", .{});
    const sessions = try Io.Dir.path.join(arena, &.{ base, "state" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "work" });

    var journal: Journal = undefined;
    {
        const dir = try openDir(io, sessions, cwd);
        defer dir.close(io);
        try testing.expectEqual(null, try lastUsed(testing.allocator, io, dir));
        // Files written one after the other can have the same time, so each one gets its own.
        for ([_][]const u8{
            "20260102T030405-0123abcd",
            "20260102T030406-00000000",
            "20260101T235959-ffffffff",
        }, 1..) |id, second| {
            try journal.create(io, dir, id, cwd);
            _ = try journal.user(.{ .text = "hi" }, 0);
            journal.close();
            try setModified(io, dir, id, @intCast(second));
        }
    }
    {
        const dir = try openDir(io, sessions, try Io.Dir.path.join(arena, &.{ base, "link" }));
        defer dir.close(io);
        try testing.expectEqualStrings("20260101T235959-ffffffff", &(try lastUsed(testing.allocator, io, dir)).?);

        // A session that was started earlier and used later is the one to go on with.
        const loaded = try journal.open(testing.allocator, io, dir, "20260102T030405-0123abcd", null);
        loaded.deinit(testing.allocator);
        _ = try journal.user(.{ .text = "more" }, 0);
        journal.close();
        try testing.expectEqualStrings("20260102T030405-0123abcd", &(try lastUsed(testing.allocator, io, dir)).?);
    }
    {
        const dir = try openDir(io, sessions, try Io.Dir.path.join(arena, &.{ base, "other" }));
        defer dir.close(io);
        try testing.expectEqual(null, try lastUsed(testing.allocator, io, dir));

        try journal.create(io, dir, "20260103T000000-00000000", cwd);
        journal.close();
        try testing.expectEqual(null, try lastUsed(testing.allocator, io, dir));
        try journal.create(io, dir, "20260102T000000-00000000", cwd);
        _ = try journal.user(.{ .text = "hi" }, 0);
        journal.close();
        try setModified(io, dir, "20260102T000000-00000000", 1);
        try setModified(io, dir, "20260103T000000-00000000", 3);
        try testing.expectEqualStrings("20260102T000000-00000000", &(try lastUsed(testing.allocator, io, dir)).?);
        const empty = try journal.open(testing.allocator, io, dir, "20260103T000000-00000000", null);
        empty.deinit(testing.allocator);
        journal.close();
        try setModified(io, dir, "20260103T000000-00000000", 3);

        // A damaged session is not skipped, so that opening it reports what is wrong.
        const newer = "20260102T120000-00000000";
        const long_cwd: [Journal.max_header_len]u8 = @splat('w');
        const long_header = "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ newer ++
            "\",\"cwd\":\"/" ++ long_cwd ++ "\",\"time\":1}\n";
        for ([_][]const u8{
            "{\"type\":\"session\"}\nnot json\n",
            "not json\n",
            "{\"type\":\"session\",\"version\":3,\"id\":\"" ++ newer ++ "\",\"cwd\":\"/w\",\"time\":1}\n",
            "{\"version\":1,\"id\":\"" ++ newer ++ "\",\"cwd\":\"/w\",\"time\":1}\n",
            long_header,
        }) |data| {
            try dir.writeFile(io, .{ .sub_path = newer ++ Journal.extension, .data = data });
            try setModified(io, dir, newer, 2);
            try testing.expectEqualStrings(newer, &(try lastUsed(testing.allocator, io, dir)).?);
            try dir.deleteFile(io, newer ++ Journal.extension);
        }

        // A header that a journal writes for the longest cwd is still only a header.
        const escaped_cwd: [Io.Dir.max_path_bytes - 1]u8 = @splat(1);
        try journal.create(io, dir, newer, &escaped_cwd);
        journal.close();
        try setModified(io, dir, newer, 2);
        try testing.expectEqualStrings("20260102T000000-00000000", &(try lastUsed(testing.allocator, io, dir)).?);
        try dir.deleteFile(io, newer ++ Journal.extension);

        // A session that another core writes is not skipped, so that opening it reports that.
        for ([_]bool{ false, true }) |has_record| {
            var held: Journal = undefined;
            try held.create(io, dir, newer, cwd);
            defer dir.deleteFile(io, newer ++ Journal.extension) catch {};
            defer held.close();
            if (has_record) _ = try held.user(.{ .text = "hi" }, 0);
            try setModified(io, dir, newer, 2);
            try testing.expectEqualStrings(newer, &(try lastUsed(testing.allocator, io, dir)).?);
        }
    }

    var name_buffer: [max_name_bytes]u8 = undefined;
    const name = readableName(&name_buffer, cwd);
    try testing.expectEqualStrings(
        cwd,
        try tmp.dir.readFileAlloc(io, try Io.Dir.path.join(arena, &.{ "state", name, "path" }), arena, .limited(4096)),
    );
}

test "a session directory is named after the working directory" {
    var name_buffer: [max_name_bytes]u8 = undefined;
    try testing.expectEqualStrings(
        "-home-user-src-jig",
        readableName(&name_buffer, "/home/user/src/jig"),
    );
    try testing.expectEqualStrings("-a-b-c.d_e-f", readableName(&name_buffer, "/a b//c.d_e-f"));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const sessions = try Io.Dir.path.join(arena, &.{ base, "state" });

    try tmp.dir.createDirPath(io, "a-b");
    const dashed = try Io.Dir.path.join(arena, &.{ base, "a-b" });
    (try openDir(io, sessions, dashed)).close(io);
    const dashed_name = readableName(&name_buffer, dashed);
    const dashed_dir = try Io.Dir.path.join(arena, &.{ "state", dashed_name });
    try testing.expectEqualStrings(dashed, try tmp.dir.readFileAlloc(
        io,
        try Io.Dir.path.join(arena, &.{ dashed_dir, "path" }),
        arena,
        .limited(4096),
    ));

    try tmp.dir.createDirPath(io, "a/b");
    const nested = try Io.Dir.path.join(arena, &.{ base, "a", "b" });
    try testing.expectEqualStrings(dashed_name, readableName(&name_buffer, nested));
    {
        const dir = try openDir(io, sessions, nested);
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "marker", .data = "" });
    }
    {
        const dir = try openDirExisting(io, sessions, nested);
        defer dir.close(io);
        _ = try dir.statFile(io, "marker", .{});
    }
    {
        const dir = try openDir(io, sessions, dashed);
        defer dir.close(io);
        try testing.expectError(error.FileNotFound, dir.statFile(io, "marker", .{}));
    }

    const segment: [100]u8 = @splat('x');
    const long_rel = try Io.Dir.path.join(arena, &.{ &segment, &segment, &segment });
    try tmp.dir.createDirPath(io, long_rel);
    const long = try Io.Dir.path.join(arena, &.{ base, long_rel });
    {
        const dir = try openDir(io, sessions, long);
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "marker", .data = "" });
    }
    {
        const dir = try openDirExisting(io, sessions, long);
        defer dir.close(io);
        _ = try dir.statFile(io, "marker", .{});
    }
}

/// An Io that fails to create a file named "path" with FileNotFound until
/// `failures` reaches zero.
const MissingPathIo = struct {
    var vtable: Io.VTable = undefined;
    var inner: *const Io.VTable = undefined;
    var failures: usize = 0;

    fn io(base: Io, count: usize) Io {
        inner = base.vtable;
        vtable = base.vtable.*;
        vtable.dirCreateFileAtomic = dirCreateFileAtomic;
        failures = count;
        return .{ .userdata = base.userdata, .vtable = &vtable };
    }

    fn dirCreateFileAtomic(
        userdata: ?*anyopaque,
        dir: Io.Dir,
        sub_path: []const u8,
        options: Io.Dir.CreateFileAtomicOptions,
    ) Io.Dir.CreateFileAtomicError!Io.File.Atomic {
        if (failures > 0 and std.mem.eql(u8, sub_path, "path")) {
            failures -= 1;
            return error.FileNotFound;
        }
        return inner.dirCreateFileAtomic(userdata, dir, sub_path, options);
    }
};

test "opening a session directory writes its path file only when the path differs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const sessions = try Io.Dir.path.join(arena, &.{ base, "state" });

    const dir = try openDir(io, sessions, base);
    defer dir.close(io);
    const written = try dir.statFile(io, "path", .{});
    (try openDir(io, sessions, base)).close(io);
    try testing.expectEqual(written.inode, (try dir.statFile(io, "path", .{})).inode);

    try dir.deleteFile(io, "path");
    try dir.writeFile(io, .{ .sub_path = "path", .data = "" });
    const again = try openDir(io, sessions, base);
    defer again.close(io);
    try testing.expectEqualStrings(base, try dir.readFileAlloc(io, "path", arena, .limited(4096)));
}

test "a working directory with an empty path file keeps the hashed directory that it already uses" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const sessions = try Io.Dir.path.join(arena, &.{ base, "state" });

    const readable = try openDir(io, sessions, base);
    defer readable.close(io);
    try readable.writeFile(io, .{ .sub_path = "path", .data = "/other" });
    {
        const hashed = try openDir(io, sessions, base);
        defer hashed.close(io);
        try hashed.writeFile(io, .{ .sub_path = "marker", .data = "" });
    }
    try readable.writeFile(io, .{ .sub_path = "path", .data = "" });
    const again = try openDir(io, sessions, base);
    defer again.close(io);
    _ = try again.statFile(io, "marker", .{});
}

test "a session directory opens when creating its path file fails at first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const sessions = try Io.Dir.path.join(arena, &.{ base, "state" });

    const dir = try openDir(MissingPathIo.io(testing.io, 3), sessions, base);
    defer dir.close(testing.io);
    try testing.expectEqualStrings(base, try dir.readFileAlloc(testing.io, "path", arena, .limited(4096)));

    try dir.deleteFile(testing.io, "path");
    try testing.expectError(
        error.FileNotFound,
        openDir(MissingPathIo.io(testing.io, std.math.maxInt(usize)), sessions, base),
    );
}

test "list scans cwd or all session dirs with previews, counts, lock state and sort order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.createDirPath(io, "alpha");
    try tmp.dir.createDirPath(io, "beta");
    const state = try Io.Dir.path.join(arena, &.{ base, "state" });
    const alpha = try Io.Dir.path.join(arena, &.{ base, "alpha" });
    const beta = try Io.Dir.path.join(arena, &.{ base, "beta" });

    // Missing root returns empty without creating anything.
    const empty = try list(testing.allocator, io, state, alpha);
    defer freeSummaries(testing.allocator, empty);
    try testing.expectEqual(@as(usize, 0), empty.len);

    const alpha_dir = try openDir(io, state, alpha);
    defer alpha_dir.close(io);
    const beta_dir = try openDir(io, state, beta);
    defer beta_dir.close(io);

    var j: Journal = undefined;
    // Older alpha session with multi-line prompt and 3 messages (2 user, 1 assistant).
    const a1 = "20260102T010000-00000001";
    try j.create(io, alpha_dir, a1, alpha);
    _ = try j.user(.{ .text = "  first\n\tline   here  " }, 0);
    _ = try j.assistant("fake", .{ .text = "ok", .tool_calls = &.{} }, &.{}, 0);
    _ = try j.user(.{ .text = "second prompt" }, 0);
    j.close();
    j.close(); // Idempotent close.
    try setModified(io, alpha_dir, a1, 100);

    // Empty alpha session should be skipped.
    const a_empty = "20260102T050000-00000002";
    try j.create(io, alpha_dir, a_empty, alpha);
    j.close();
    try setModified(io, alpha_dir, a_empty, 500);

    // Locked alpha session (newer than a1).
    const a2 = "20260102T020000-00000003";
    var held: Journal = undefined;
    try held.create(io, alpha_dir, a2, alpha);
    defer held.close();
    _ = try held.user(.{ .text = "active work" }, 0);
    try setModified(io, alpha_dir, a2, 200);

    // Beta session (newest overall).
    const b1 = "20260102T030000-00000004";
    try j.create(io, beta_dir, b1, beta);
    _ = try j.user(.{ .text = "beta task" }, 0);
    j.close();
    try setModified(io, beta_dir, b1, 300);

    // Corrupt files are skipped without failing the listing.
    try alpha_dir.writeFile(io, .{ .sub_path = "20260102T040000-00000005" ++ Journal.extension, .data = "not json\n" });

    // Cwd-only listing for alpha: a2 (mtime 200, locked), then a1 (mtime 100, unlocked).
    const alpha_only = try list(testing.allocator, io, state, alpha);
    defer freeSummaries(testing.allocator, alpha_only);
    try testing.expectEqual(@as(usize, 2), alpha_only.len);
    try testing.expectEqualStrings(a2, alpha_only[0].id);
    try testing.expectEqualStrings(alpha, alpha_only[0].cwd);
    try testing.expectEqualStrings("active work", alpha_only[0].preview);
    try testing.expect(alpha_only[0].locked);
    try testing.expectEqual(@as(i64, 200_000), alpha_only[0].mtime_ms);

    try testing.expectEqualStrings(a1, alpha_only[1].id);
    try testing.expectEqualStrings("first line here", alpha_only[1].preview);
    try testing.expect(!alpha_only[1].locked);

    // All-directories listing: b1 (300), a2 (200), a1 (100).
    const all = try list(testing.allocator, io, state, null);
    defer freeSummaries(testing.allocator, all);
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings(b1, all[0].id);
    try testing.expectEqualStrings(beta, all[0].cwd);
    try testing.expectEqualStrings(a2, all[1].id);
    try testing.expectEqualStrings(a1, all[2].id);

    // openDirExisting finds beta's session dir even after beta directory is removed.
    try tmp.dir.deleteDir(io, "beta");
    const found = try openDirExisting(io, state, beta);
    defer found.close(io);
    var reopen: Journal = undefined;
    const loaded = try reopen.open(testing.allocator, io, found, b1, null);
    defer loaded.deinit(testing.allocator);
    defer reopen.close();
    try testing.expectEqualStrings(b1, loaded.id);
}

test "list reads the latest title record and clears it on an empty title" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.createDirPath(io, "work");
    const state = try Io.Dir.path.join(arena, &.{ base, "state" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "work" });
    const dir = try openDir(io, state, cwd);
    defer dir.close(io);

    var j: Journal = undefined;
    const s1 = "20260102T010000-00000001";
    try j.create(io, dir, s1, cwd);
    _ = try j.user(.{ .text = "first prompt" }, 0);
    try j.setTitle("initial title");
    try j.setTitle("final title");
    j.close();
    try setModified(io, dir, s1, 300);

    const s2 = "20260102T020000-00000002";
    try j.create(io, dir, s2, cwd);
    _ = try j.user(.{ .text = "second prompt" }, 0);
    try j.setTitle("temporary");
    try j.setTitle("");
    j.close();
    try setModified(io, dir, s2, 200);

    const s3 = "20260102T030000-00000003";
    try j.create(io, dir, s3, cwd);
    _ = try j.user(.{ .text = "untitled prompt" }, 0);
    j.close();
    try setModified(io, dir, s3, 100);

    const items = try list(testing.allocator, io, state, cwd);
    defer freeSummaries(testing.allocator, items);
    try testing.expectEqual(@as(usize, 3), items.len);
    try testing.expectEqualStrings("final title", items[0].title);
    try testing.expectEqualStrings("first prompt", items[0].preview);
    try testing.expectEqualStrings("", items[1].title);
    try testing.expectEqualStrings("second prompt", items[1].preview);
    try testing.expectEqualStrings("", items[2].title);
    try testing.expectEqualStrings("untitled prompt", items[2].preview);
}

test "list reads records with their fields in another order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "work");
    const state = try Io.Dir.path.join(arena, &.{ base, "state" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "work" });
    const dir = try openDir(io, state, cwd);
    defer dir.close(io);
    const sid = "20260102T010000-00000001";
    try dir.writeFile(io, .{ .sub_path = sid ++ Journal.extension, .data = "{\"id\":\"" ++ sid ++
        "\",\"version\":1,\"type\":\"session\",\"cwd\":\"/\",\"time\":0}\n" ++
        "{\"text\":\"a prompt\",\"time\":1,\"parent\":null,\"id\":0,\"type\":\"user\"}\n" ++
        "{\"id\":1,\"parent\":0,\"time\":2,\"title\":\"a title\",\"type\":\"title\"}\n" });

    const items = try list(testing.allocator, io, state, cwd);
    defer freeSummaries(testing.allocator, items);
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("a title", items[0].title);
    try testing.expectEqualStrings("a prompt", items[0].preview);
}

test "findSessionCwd locates a saved session across session directories" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "work" });
    try Io.Dir.cwd().createDirPath(io, cwd);

    const dir = try openDir(io, state, cwd);
    defer dir.close(io);

    var j: Journal = undefined;
    const sid = "20260102T040000-abcdef01";
    try j.create(io, dir, sid, cwd);
    _ = try j.user(.{ .text = "hello" }, 0);
    j.close();

    const found = try findSessionCwd(arena, io, state, sid);
    try testing.expectEqualStrings(cwd, found.?);
    try testing.expectEqual(@as(?[]const u8, null), try findSessionCwd(arena, io, state, "missing"));
    try testing.expectEqual(@as(?[]const u8, null), try findSessionCwd(arena, io, state, "../escape"));
}

test "deleteSession removes journal and companion directory, and refuses locked or missing sessions" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "work" });
    try Io.Dir.cwd().createDirPath(io, cwd);

    const dir = try openDir(io, state, cwd);
    defer dir.close(io);

    var j: Journal = undefined;
    const sid = "20260102T050000-abcdef02";
    try j.create(io, dir, sid, cwd);
    _ = try j.user(.{ .text = "hello" }, 0);
    try dir.createDirPath(io, sid ++ "/output");
    try dir.writeFile(io, .{ .sub_path = sid ++ "/output/call.txt", .data = "out" });

    // Locked journal cannot be deleted.
    try testing.expectError(error.Busy, deleteSession(io, state, sid));
    j.close();

    // Invalid or unknown IDs return NotFound.
    try testing.expectError(error.NotFound, deleteSession(io, state, "../escape"));
    try testing.expectError(error.NotFound, deleteSession(io, state, "20260102T050000-00000000"));

    // Unlocked journal and its companion directory are removed.
    try deleteSession(io, state, sid);
    try testing.expectError(error.FileNotFound, dir.statFile(io, sid ++ Journal.extension, .{}));
    try testing.expectError(error.FileNotFound, dir.statFile(io, sid, .{}));
    try testing.expectError(error.NotFound, deleteSession(io, state, sid));
}

test "search matches multi-word queries across user, assistant, title, and tool_result records" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "work" });
    try Io.Dir.cwd().createDirPath(io, cwd);

    const dir = try openDir(io, state, cwd);
    defer dir.close(io);

    var j: Journal = undefined;
    const s1 = "20260102T070000-abcdef11";
    try j.create(io, dir, s1, cwd);
    _ = try j.user(.{ .text = "Investigate flaky quartz timer in scheduler" }, 0);
    _ = try j.assistant("fake", .{
        .text = "Found the root cause in backoff retry loop.",
        .tool_calls = &.{},
    }, &.{}, 0);
    j.close();

    const s2 = "20260102T080000-abcdef22";
    try j.create(io, dir, s2, cwd);
    _ = try j.user(.{ .text = "Unrelated billing cleanup" }, 0);
    _ = try j.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 1,
        .name = "ci.status",
        .text = "Visible post sapphire build",
        .visibility = .both,
    }, 1);
    _ = try j.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 2,
        .name = "ci.internal",
        .text = "Hidden obsidian watcher note",
        .visibility = .agent,
    }, 2);
    _ = try j.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 3,
        .name = "ci.metric",
        .data = "{\"tag\":\"topaz\"}",
    }, 3);
    try j.setTitle("Quarterly Quartz Audit");
    j.close();

    const both = try search(testing.allocator, arena, io, state, "quartz", 10);
    try testing.expectEqual(@as(usize, 2), both.len);
    try testing.expectEqualStrings(s2, both[0].id);
    try testing.expectEqualStrings(s1, both[1].id);
    try testing.expect(findIgnoreCase(both[0].snippet, "quartz") != null);

    const post_hit = try search(testing.allocator, arena, io, state, "sapphire", 10);
    try testing.expectEqual(@as(usize, 1), post_hit.len);
    try testing.expectEqualStrings(s2, post_hit[0].id);

    const hidden_hit = try search(testing.allocator, arena, io, state, "obsidian", 10);
    try testing.expectEqual(@as(usize, 0), hidden_hit.len);

    const data_hit = try search(testing.allocator, arena, io, state, "topaz", 10);
    try testing.expectEqual(@as(usize, 0), data_hit.len);

    const narrow = try search(testing.allocator, arena, io, state, "QUARTZ backoff", 10);
    try testing.expectEqual(@as(usize, 1), narrow.len);
    try testing.expectEqualStrings(s1, narrow[0].id);

    const none = try search(testing.allocator, arena, io, state, "nonexistent-needle", 10);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "search leaves out the results of hidden calls" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const dir = try openDir(io, state, base);
    defer dir.close(io);
    var journal: Journal = undefined;
    try journal.create(io, dir, "20260102T070000-abcdef11", base);
    _ = try journal.assistant("fake", .{ .text = "", .tool_calls = &.{
        .{ .id = "c1", .name = "quiet", .args_json = "{}" },
        .{ .id = "c2", .name = "bash", .args_json = "{}" },
    } }, &.{ .nothing, .{ .view = .{ .summary = .{ .text = "ls" } } } }, 1);
    _ = try journal.toolResult("c1", false, .{ .text = "sapphire" }, &.{}, 2);
    _ = try journal.toolResult("c2", false, .{ .text = "quartz" }, &.{}, 3);
    journal.close();

    try testing.expectEqual(0, (try search(testing.allocator, arena, io, state, "sapphire", 10)).len);
    try testing.expectEqual(1, (try search(testing.allocator, arena, io, state, "quartz", 10)).len);
}

test "search finds quoted text and text in long records" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const dir = try openDir(io, state, base);
    defer dir.close(io);

    const id = "20260102T070000-abcdef11";
    var journal: Journal = undefined;
    try journal.create(io, dir, id, base);
    _ = try journal.user(.{ .text = "why does C:\\temp\\log say \"no entry\"" }, 0);
    const long = try arena.alloc(u8, 300 * 1024);
    @memset(long, 'x');
    _ = try journal.assistant("fake", .{
        .text = try std.mem.concat(arena, u8, &.{ long, " sapphire" }),
        .tool_calls = &.{},
    }, &.{}, 0);
    journal.close();

    for ([_][]const u8{ "\"no", "c:\\temp\\log", "sapphire" }) |query| {
        const found = try search(testing.allocator, arena, io, state, query, 10);
        try testing.expectEqual(1, found.len);
        try testing.expect(findIgnoreCase(found[0].snippet, query) != null);
    }
}

test "a compressed session is listed, searched, found, continued and deleted" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "work" });
    try Io.Dir.cwd().createDirPath(io, cwd);
    const dir = try openDir(io, state, cwd);
    defer dir.close(io);

    var j: Journal = undefined;
    const old = "20260102T070000-abcdef11";
    try j.create(io, dir, old, cwd);
    _ = try j.user(.{ .text = "an older prompt" }, 0);
    j.close();
    try setModified(io, dir, old, 100);
    const cold = "20260102T080000-abcdef22";
    try j.create(io, dir, cold, cwd);
    _ = try j.user(.{ .text = "Investigate the quartz   timer" }, 0);
    try j.setTitle("Quartz audit");
    j.close();
    try Journal.compressSession(testing.allocator, io, dir, cold);

    const items = try list(testing.allocator, io, state, null);
    defer freeSummaries(testing.allocator, items);
    try testing.expectEqual(2, items.len);
    try testing.expectEqualStrings(cold, items[0].id);
    try testing.expectEqualStrings(cwd, items[0].cwd);
    try testing.expectEqualStrings("Quartz audit", items[0].title);
    try testing.expectEqualStrings("Investigate the quartz timer", items[0].preview);
    try testing.expect(!items[0].locked);

    const found = try search(testing.allocator, arena, io, state, "quartz timer", 10);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings(cold, found[0].id);
    try testing.expectEqualStrings(cwd, (try findSessionCwd(arena, io, state, cold)).?);
    try testing.expectEqualStrings(cold, &(try lastUsed(testing.allocator, io, dir)).?);

    try j.create(io, dir, cold, cwd);
    _ = try j.user(.{ .text = "a newer copy" }, 0);
    j.close();
    const both = try list(testing.allocator, io, state, cwd);
    defer freeSummaries(testing.allocator, both);
    try testing.expectEqual(2, both.len);
    try testing.expectEqualStrings("a newer copy", both[0].preview);

    try deleteSession(io, state, cold);
    try testing.expectError(error.FileNotFound, dir.statFile(io, cold ++ Journal.compressed_extension, .{}));
    try testing.expectError(error.FileNotFound, dir.statFile(io, cold ++ Journal.extension, .{}));
    try testing.expectError(error.NotFound, deleteSession(io, state, cold));
}

test "resumed compressed sessions ignore stale sealed headers and corrupt gz stays a lastUsed candidate" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "work" });
    try Io.Dir.cwd().createDirPath(io, cwd);
    const dir = try openDir(io, state, cwd);
    defer dir.close(io);

    const sid = "20260102T090000-abcdef33";
    var j: Journal = undefined;
    try j.create(io, dir, sid, cwd);
    _ = try j.user(.{ .text = "first prompt" }, 0);
    try j.setTitle("Old title");
    j.close();
    try Journal.compressSession(testing.allocator, io, dir, sid);

    // Reopen and update title without re-compressing.
    const loaded = try j.open(testing.allocator, io, dir, sid, null);
    defer loaded.deinit(testing.allocator);
    try j.setTitle("Updated title");
    j.close();

    const items = try list(testing.allocator, io, state, cwd);
    defer freeSummaries(testing.allocator, items);
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("Updated title", items[0].title);

    // A corrupt compressed session must not be silently skipped by lastUsed.
    const bad = "20260102T100000-abcdef44";
    try dir.writeFile(io, .{ .sub_path = bad ++ Journal.compressed_extension, .data = "\x1f\x8b\x08\x00broken" });
    try setModified(io, dir, sid, 100);
    const f = try dir.openFile(io, bad ++ Journal.compressed_extension, .{ .mode = .read_write });
    defer f.close(io);
    try f.setTimestamps(io, .{
        .access_timestamp = .{ .new = Io.Timestamp.fromNanoseconds(200 * std.time.ns_per_s) },
        .modify_timestamp = .{ .new = Io.Timestamp.fromNanoseconds(200 * std.time.ns_per_s) },
    });
    try testing.expectEqualStrings(bad, &(try lastUsed(testing.allocator, io, dir)).?);
}

test "user prompts with large inline images remain previewable and searchable" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "work" });
    try Io.Dir.cwd().createDirPath(io, cwd);
    const dir = try openDir(io, state, cwd);
    defer dir.close(io);

    const big_img = try arena.alloc(u8, 512 * 1024);
    @memset(big_img, 'A');
    const sid = "20260102T110000-abcdef55";
    var j: Journal = undefined;
    try j.create(io, dir, sid, cwd);
    _ = try j.user(.{
        .text = "Check this sapphire diagram",
        .occurrences = &.{.{ .range = null, .payload = 0 }},
        .payloads = &.{.{ .image = .{ .media_type = "image/png", .data = big_img } }},
    }, 0);
    j.close();

    const items = try list(testing.allocator, io, state, cwd);
    defer freeSummaries(testing.allocator, items);
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("Check this sapphire diagram", items[0].preview);

    const found = try search(testing.allocator, arena, io, state, "sapphire diagram", 10);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings(sid, found[0].id);
}

test "resolveResumeCwd prefers last existing recorded cwd, then fallback, then nearest ancestor" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const repo = try Io.Dir.path.join(arena, &.{ base, "repo" });
    const ws = try Io.Dir.path.join(arena, &.{ repo, ".workspaces", "gone" });
    const other = try Io.Dir.path.join(arena, &.{ base, "other" });
    try Io.Dir.cwd().createDirPath(io, ws);
    try Io.Dir.cwd().createDirPath(io, other);

    const sid_cd = "20260102T120000-abcdef66";
    const sid_plain = "20260102T120001-abcdef77";
    const ws_dir = try openDir(io, state, ws);
    defer ws_dir.close(io);
    {
        var j: Journal = undefined;
        try j.create(io, ws_dir, sid_cd, ws);
        _ = try j.user(.{ .text = "hello" }, 0);
        try j.changeDir(repo);
        j.close();
    }
    {
        var j: Journal = undefined;
        try j.create(io, ws_dir, sid_plain, ws);
        _ = try j.user(.{ .text = "world" }, 0);
        j.close();
    }

    try testing.expectEqualStrings(ws, (try resolveResumeCwd(arena, io, state, sid_cd, ws, other)).?);

    try Io.Dir.cwd().deleteTree(io, ws);
    try testing.expectEqualStrings(repo, (try resolveResumeCwd(arena, io, state, sid_cd, ws, other)).?);
    try testing.expectEqualStrings(other, (try resolveResumeCwd(arena, io, state, sid_plain, ws, other)).?);
    const ws_parent = try Io.Dir.path.join(arena, &.{ repo, ".workspaces" });
    try testing.expectEqualStrings(ws_parent, (try resolveResumeCwd(arena, io, state, sid_plain, ws, null)).?);
}

test "moveSession relocates journal and companion dir out of a deleted directory and cleans up" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const repo = try Io.Dir.path.join(arena, &.{ base, "repo" });
    const ws = try Io.Dir.path.join(arena, &.{ repo, "ws" });
    try Io.Dir.cwd().createDirPath(io, ws);

    const sid = "20260102T120002-abcdef88";
    {
        const ws_dir = try openDir(io, state, ws);
        defer ws_dir.close(io);
        var j: Journal = undefined;
        try j.create(io, ws_dir, sid, ws);
        _ = try j.user(.{ .text = "saved prompt" }, 0);
        j.close();
        try ws_dir.createDirPath(io, try arena.print("{s}/agents", .{sid}));
        try ws_dir.writeFile(io, .{ .sub_path = try arena.print("{s}/agents/1.jsonl", .{sid}), .data = "{}\n" });
    }

    try Io.Dir.cwd().deleteTree(io, ws);

    const repo_dir = try openDir(io, state, repo);
    defer repo_dir.close(io);

    const moved_from = try moveSession(arena, io, state, sid, repo_dir);
    try testing.expectEqualStrings(ws, moved_from.?);
    try testing.expectEqual(@as(?[]const u8, null), try moveSession(arena, io, state, sid, repo_dir));

    _ = try repo_dir.statFile(io, try arena.print("{s}/agents/1.jsonl", .{sid}), .{});
    const items = try list(testing.allocator, io, state, repo);
    defer freeSummaries(testing.allocator, items);
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings(sid, items[0].id);
    try testing.expectEqualStrings(repo, items[0].cwd);

    var state_dir = try Io.Dir.cwd().openDir(io, state, .{ .iterate = true });
    defer state_dir.close(io);
    var dir_count: usize = 0;
    var iter = state_dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind == .directory) dir_count += 1;
    }
    try testing.expectEqual(@as(usize, 1), dir_count);
}

test "list returns persisted session vars from plain and sealed journals" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "ws" });
    try Io.Dir.cwd().createDirPath(io, cwd);

    const dir = try openDir(io, state, cwd);
    defer dir.close(io);

    var j: Journal = undefined;
    const sid = "20260102T060000-abcdef03";
    try j.create(io, dir, sid, cwd);
    _ = try j.user(.{ .text = "hi" }, 10);
    try j.setVar(.session, "project", "\"/repo\"");
    try j.setVar(.session, "ephemeral", "true");
    try j.setVar(.session, "ephemeral", null);
    try j.setVar(.agent, "phase", "1");
    j.close();

    const plain_items = try list(testing.allocator, io, state, cwd);
    defer freeSummaries(testing.allocator, plain_items);
    try testing.expectEqual(@as(usize, 1), plain_items.len);
    try testing.expectEqualStrings("{\"project\":\"/repo\"}", plain_items[0].vars);
}

test "SummaryCache reuses unchanged files, refreshes lock state, invalidates on change, and prunes deleted files" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "ws" });
    try Io.Dir.cwd().createDirPath(io, cwd);

    const dir = try openDir(io, state, cwd);
    defer dir.close(io);

    const sid1 = "20260103T060000-abcdef01";
    const sid2 = "20260103T070000-abcdef02";
    const sid_empty = "20260103T080000-abcdef03";
    {
        var j1: Journal = undefined;
        try j1.create(io, dir, sid1, cwd);
        _ = try j1.user(.{ .text = "first" }, 10);
        j1.close();
        var j2: Journal = undefined;
        try j2.create(io, dir, sid2, cwd);
        _ = try j2.user(.{ .text = "second" }, 20);
        j2.close();
        var j3: Journal = undefined;
        try j3.create(io, dir, sid_empty, cwd);
        j3.close();
    }

    var cache: SummaryCache = .{};
    defer cache.deinit(testing.allocator);

    const first = try listWithOptions(testing.allocator, io, state, null, .{ .cache = &cache });
    defer freeSummaries(testing.allocator, first);
    try testing.expectEqual(@as(usize, 2), first.len);
    try testing.expectEqual(@as(usize, 3), cache.scans);

    const second = try listWithOptions(testing.allocator, io, state, null, .{ .cache = &cache });
    defer freeSummaries(testing.allocator, second);
    try testing.expectEqual(@as(usize, 2), second.len);
    try testing.expectEqual(@as(usize, 3), cache.scans);

    {
        const locked_file = try dir.openFile(io, sid1 ++ Journal.extension, .{
            .mode = .read_write,
            .lock = .exclusive,
            .lock_nonblocking = true,
        });
        defer locked_file.close(io);
        const third = try listWithOptions(testing.allocator, io, state, null, .{ .cache = &cache });
        defer freeSummaries(testing.allocator, third);
        try testing.expectEqual(@as(usize, 3), cache.scans);
        var saw_locked = false;
        for (third) |item| {
            if (std.mem.eql(u8, item.id, sid1)) {
                try testing.expect(item.locked);
                saw_locked = true;
            } else {
                try testing.expect(!item.locked);
            }
        }
        try testing.expect(saw_locked);
    }

    {
        var reopened: Journal = undefined;
        var loaded = try reopened.open(testing.allocator, io, dir, sid1, null);
        defer loaded.deinit(testing.allocator);
        try reopened.setTitle("updated");
        reopened.close();
    }
    const fourth = try listWithOptions(testing.allocator, io, state, null, .{ .cache = &cache });
    defer freeSummaries(testing.allocator, fourth);
    try testing.expectEqual(@as(usize, 4), cache.scans);
    for (fourth) |item| {
        if (std.mem.eql(u8, item.id, sid1)) {
            try testing.expectEqualStrings("updated", item.title);
        }
    }

    try dir.deleteFile(io, sid2 ++ Journal.extension);
    const fifth = try listWithOptions(testing.allocator, io, state, null, .{ .cache = &cache });
    defer freeSummaries(testing.allocator, fifth);
    try testing.expectEqual(@as(usize, 1), fifth.len);
    try testing.expectEqual(@as(usize, 4), cache.scans);
    try testing.expectEqual(@as(usize, 2), cache.entries.count());
}

test "listWithOptions skips disk reads for skip_ids and records their file mtimes" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try Io.Dir.path.join(arena, &.{ base, "sessions" });
    const cwd = try Io.Dir.path.join(arena, &.{ base, "ws" });
    try Io.Dir.cwd().createDirPath(io, cwd);

    const dir = try openDir(io, state, cwd);
    defer dir.close(io);

    const sid1 = "20260104T060000-abcdef01";
    const sid2 = "20260104T070000-abcdef02";
    {
        var j1: Journal = undefined;
        try j1.create(io, dir, sid1, cwd);
        _ = try j1.user(.{ .text = "live session" }, 10);
        j1.close();
        var j2: Journal = undefined;
        try j2.create(io, dir, sid2, cwd);
        _ = try j2.user(.{ .text = "saved session" }, 20);
        j2.close();
    }
    const stat1 = try dir.statFile(io, sid1 ++ Journal.extension, .{});
    const expected_mtime: i64 = @intCast(@divTrunc(stat1.mtime.nanoseconds, std.time.ns_per_ms));

    var skip: std.StringHashMapUnmanaged(void) = .empty;
    try skip.put(arena, sid1, {});
    var mtimes: std.StringHashMapUnmanaged(i64) = .empty;
    var cache: SummaryCache = .{};
    defer cache.deinit(testing.allocator);

    const items = try listWithOptions(testing.allocator, io, state, null, .{
        .cache = &cache,
        .skip_ids = &skip,
        .skipped_mtimes = &mtimes,
        .skipped_mtimes_alloc = arena,
    });
    defer freeSummaries(testing.allocator, items);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings(sid2, items[0].id);
    try testing.expectEqual(@as(usize, 1), cache.scans);
    try testing.expectEqual(@as(?i64, expected_mtime), mtimes.get(sid1));
}
