//! Tree-sitter syntax highlighting with dynamic grammar loading.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const builtin = @import("builtin");

const ts = @import("treesitter_c");

const Locked = @import("../../base/locked.zig").Locked;
const tripwire = @import("../../base/tripwire.zig");
const markdown = @import("../../markdown/markdown.zig");
const md_source = @import("../../markdown/source.zig");
const helpers = @import("../../testing.zig");

const below_prefix = "share/jig/grammars";
const lib_filename = if (builtin.os.tag.isDarwin()) "parser.dylib" else "parser.so";
const query_filename = "highlights.scm";
const max_query_bytes = 1024 * 1024;

/// Highlight token category mapped from tree-sitter highlight capture names.
pub const Kind = enum {
    keyword,
    string,
    comment,
    number,
    type,
    function,
    operator,
    punctuation,
};

/// Non-overlapping byte range within highlighted source text.
pub const Range = struct {
    start: usize,
    end: usize,
    kind: Kind,
};

pub const Error = error{
    OutOfMemory,
    InvalidQuery,
    ParserLanguage,
};

const CompiledQuery = struct {
    query: *ts.TSQuery,
    capture_kinds: []?Kind,

    fn deinit(self: CompiledQuery, gpa: Allocator) void {
        ts.ts_query_delete(self.query);
        gpa.free(self.capture_kinds);
    }
};

const LoadedGrammar = struct {
    lib: std.DynLib,
    language: *const ts.TSLanguage,
    compiled: CompiledQuery,

    fn deinit(self: *LoadedGrammar, gpa: Allocator) void {
        self.compiled.deinit(gpa);
        self.lib.close();
        self.* = undefined;
    }
};

const Entry = union(enum) {
    loaded: LoadedGrammar,
    loading,
    missing,
    failed,
};

const Completed = struct {
    canonical: []u8,
    entry: Entry,
    notice: ?[]u8,
};

const LoadResult = struct {
    entry: Entry,
    notice: ?[]u8 = null,
};

const RawCapture = struct {
    start: u32,
    end: u32,
    pattern: u16,
    order: u32,
    kind: Kind,

    fn lessThan(_: void, a: RawCapture, b: RawCapture) bool {
        if (a.start != b.start) return a.start < b.start;
        if (a.end != b.end) return a.end > b.end;
        if (a.pattern != b.pattern) return a.pattern < b.pattern;
        return a.order < b.order;
    }
};

const ActiveSpan = struct {
    end: u32,
    kind: Kind,
};

const PredicateOp = enum {
    eq,
    not_eq,
    any_of,
};

const predicate_ops: std.StaticStringMap(PredicateOp) = .initComptime(.{
    .{ "eq?", .eq },
    .{ "not-eq?", .not_eq },
    .{ "any-of?", .any_of },
});

const capture_kind_map: std.StaticStringMap(Kind) = .initComptime(.{
    .{ "keyword", .keyword },
    .{ "conditional", .keyword },
    .{ "repeat", .keyword },
    .{ "tag", .keyword },
    .{ "string", .string },
    .{ "character", .string },
    .{ "comment", .comment },
    .{ "number", .number },
    .{ "constant", .number },
    .{ "boolean", .number },
    .{ "escape", .number },
    .{ "type", .type },
    .{ "attribute", .type },
    .{ "constructor", .type },
    .{ "label", .type },
    .{ "function", .function },
    .{ "method", .function },
    .{ "operator", .operator },
    .{ "punctuation", .punctuation },
    .{ "delimiter", .punctuation },
});

const mime_map: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "text/x-shellscript", "bash" },
    .{ "application/x-sh", "bash" },
    .{ "application/x-shellscript", "bash" },
    .{ "text/x-sh", "bash" },
    .{ "text/x-bash", "bash" },
    .{ "application/json", "json" },
    .{ "text/json", "json" },
    .{ "text/javascript", "javascript" },
    .{ "application/javascript", "javascript" },
    .{ "application/x-javascript", "javascript" },
    .{ "text/ecmascript", "javascript" },
    .{ "application/ecmascript", "javascript" },
    .{ "text/x-lua", "lua" },
    .{ "application/x-lua", "lua" },
    .{ "text/x-python", "python" },
    .{ "application/x-python", "python" },
    .{ "text/x-ruby", "ruby" },
    .{ "application/x-ruby", "ruby" },
    .{ "text/typescript", "typescript" },
    .{ "application/typescript", "typescript" },
    .{ "text/x-typescript", "typescript" },
    .{ "text/x-c", "c" },
    .{ "text/x-csrc", "c" },
    .{ "text/x-chdr", "c" },
    .{ "text/x-c++", "cpp" },
    .{ "text/x-c++src", "cpp" },
    .{ "text/x-c++hdr", "cpp" },
    .{ "text/x-go", "go" },
    .{ "text/x-rust", "rust" },
    .{ "text/x-zig", "zig" },
    .{ "text/html", "html" },
    .{ "text/css", "css" },
    .{ "text/x-yaml", "yaml" },
    .{ "application/yaml", "yaml" },
    .{ "application/x-yaml", "yaml" },
    .{ "application/toml", "toml" },
    .{ "text/x-toml", "toml" },
    .{ "application/xml", "xml" },
    .{ "text/xml", "xml" },
    .{ "application/sql", "sql" },
    .{ "text/x-sql", "sql" },
    .{ "text/markdown", "markdown" },
    .{ "text/x-markdown", "markdown" },
    .{ "text/x-diff", "diff" },
});

const alias_map: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "bash", "bash" },
    .{ "sh", "bash" },
    .{ "shell", "bash" },
    .{ "zsh", "bash" },
    .{ ".bashrc", "bash" },
    .{ ".zshrc", "bash" },
    .{ ".bash_profile", "bash" },
    .{ "json", "json" },
    .{ "jsonc", "json" },
    .{ "javascript", "javascript" },
    .{ "js", "javascript" },
    .{ "mjs", "javascript" },
    .{ "cjs", "javascript" },
    .{ "jsx", "javascript" },
    .{ "lua", "lua" },
    .{ "ruby", "ruby" },
    .{ "rb", "ruby" },
    .{ "python", "python" },
    .{ "py", "python" },
    .{ "pyi", "python" },
    .{ "typescript", "typescript" },
    .{ "ts", "typescript" },
    .{ "mts", "typescript" },
    .{ "cts", "typescript" },
    .{ "tsx", "tsx" },
    .{ "c", "c" },
    .{ "h", "c" },
    .{ "cpp", "cpp" },
    .{ "cc", "cpp" },
    .{ "cxx", "cpp" },
    .{ "hpp", "cpp" },
    .{ "hh", "cpp" },
    .{ "hxx", "cpp" },
    .{ "rust", "rust" },
    .{ "rs", "rust" },
    .{ "go", "go" },
    .{ "zig", "zig" },
    .{ "zon", "zig" },
    .{ "yaml", "yaml" },
    .{ "yml", "yaml" },
    .{ "toml", "toml" },
    .{ "xml", "xml" },
    .{ "html", "html" },
    .{ "htm", "html" },
    .{ "css", "css" },
    .{ "scss", "scss" },
    .{ "sql", "sql" },
    .{ "markdown", "markdown" },
    .{ "md", "markdown" },
    .{ "make", "make" },
    .{ "makefile", "make" },
    .{ "gnumakefile", "make" },
    .{ "mk", "make" },
    .{ "dockerfile", "dockerfile" },
    .{ "cmake", "cmake" },
    .{ "cmakelists.txt", "cmake" },
    .{ "diff", "diff" },
    .{ "patch", "diff" },
    .{ "java", "java" },
    .{ "kotlin", "kotlin" },
    .{ "kt", "kotlin" },
    .{ "swift", "swift" },
    .{ "csharp", "csharp" },
    .{ "cs", "csharp" },
    .{ "php", "php" },
    .{ "nix", "nix" },
    .{ "ocaml", "ocaml" },
    .{ "ml", "ocaml" },
    .{ "haskell", "haskell" },
    .{ "hs", "haskell" },
    .{ "elixir", "elixir" },
    .{ "ex", "elixir" },
    .{ "exs", "elixir" },
    .{ "erlang", "erlang" },
    .{ "erl", "erlang" },
    .{ "clojure", "clojure" },
    .{ "clj", "clojure" },
    .{ "scala", "scala" },
    .{ "perl", "perl" },
    .{ "pl", "perl" },
    .{ "fish", "fish" },
    .{ "vim", "vim" },
    .{ "ini", "ini" },
    .{ "hcl", "hcl" },
    .{ "tf", "hcl" },
    .{ "proto", "proto" },
});

const plain_names: std.StaticStringMap(void) = .initComptime(.{
    .{ "txt", {} },
    .{ "text", {} },
    .{ "plain", {} },
    .{ "log", {} },
});

/// Highlights code using dynamically loaded tree-sitter grammars.
/// Compiles each language's query on first use and caches missing or broken grammars.
pub const Languages = struct {
    const LangFn = *const fn () callconv(.c) ?*const ts.TSLanguage;

    /// Callback invoked on a worker thread when an asynchronous grammar load finishes.
    pub const OnReady = struct {
        ctx: *anyopaque,
        call: *const fn (*anyopaque) void,
    };

    gpa: Allocator,
    io: Io,
    dirs: [][]u8,
    parser: ?*ts.TSParser = null,
    cursor: ?*ts.TSQueryCursor = null,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    pending_notice: ?[]u8 = null,
    group: Io.Group = .init,
    ready: Locked(ReadyState) = .init(.{}),
    in_flight: usize = 0,
    generation: u32 = 0,

    const ReadyState = struct {
        on_ready: ?OnReady = null,
        completed: std.ArrayList(Completed) = .empty,
        shutting_down: bool = false,
    };

    /// Creates a highlighter searching `dirs` in order for `<dir>/<lang>/parser.{dylib,so}`
    /// and `<dir>/<lang>/highlights.scm`. Parser and grammars load lazily on first use.
    pub fn init(gpa: Allocator, io: Io, dirs: []const []const u8) Allocator.Error!Languages {
        const owned = try gpa.alloc([]u8, dirs.len);
        var built: usize = 0;
        errdefer {
            for (owned[0..built]) |dir| gpa.free(dir);
            gpa.free(owned);
        }
        for (dirs, 0..) |dir, idx| {
            owned[idx] = try gpa.dupe(u8, dir);
            built += 1;
        }
        return .{ .gpa = gpa, .io = io, .dirs = owned };
    }

    /// Enables background loading and query compilation for uncached grammars.
    /// `self` must remain at a stable address until `stopAsync` or `deinit`.
    pub fn enableAsync(self: *Languages, on_ready: OnReady) void {
        const guard = self.ready.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.shutting_down = false;
        guard.value.on_ready = on_ready;
    }

    /// Stops delivering readiness callbacks and waits for in-flight grammar loads to finish.
    pub fn stopAsync(self: *Languages) void {
        {
            const guard = self.ready.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.shutting_down = true;
            guard.value.on_ready = null;
        }
        self.group.cancel(self.io);
    }

    /// Returns whether any grammar load is currently in progress.
    pub fn hasLoading(self: *const Languages) bool {
        return self.in_flight > 0;
    }

    /// Installs finished background grammar loads into the cache.
    /// Returns true if at least one grammar became ready for highlighting.
    pub fn drainReady(self: *Languages) bool {
        var any_loaded = false;
        while (true) {
            const item = blk: {
                const guard = self.ready.lock(self.io);
                defer guard.unlock(self.io);
                break :blk guard.value.completed.pop() orelse return any_loaded;
            };
            defer self.gpa.free(item.canonical);
            if (item.notice) |msg| {
                if (self.pending_notice) |old| self.gpa.free(old);
                self.pending_notice = msg;
            }
            if (self.entries.getPtr(item.canonical)) |slot| {
                assert(slot.* == .loading);
                slot.* = item.entry;
                self.in_flight -= 1;
                self.generation +%= 1;
                if (item.entry == .loaded) any_loaded = true;
            } else {
                var owned = item.entry;
                if (owned == .loaded) owned.loaded.deinit(self.gpa);
            }
        }
    }

    /// Releases cached parser, query cursor, dynamic libraries, and all compiled queries.
    pub fn deinit(self: *Languages) void {
        self.stopAsync();
        for (self.ready.inner.completed.items) |*item| {
            if (item.entry == .loaded) item.entry.loaded.deinit(self.gpa);
            if (item.notice) |msg| self.gpa.free(msg);
            self.gpa.free(item.canonical);
        }
        self.ready.inner.completed.deinit(self.gpa);
        var iter = self.entries.iterator();
        while (iter.next()) |kv| {
            switch (kv.value_ptr.*) {
                .loaded => |*grammar| grammar.deinit(self.gpa),
                .loading, .missing, .failed => {},
            }
            self.gpa.free(kv.key_ptr.*);
        }
        self.entries.deinit(self.gpa);
        for (self.dirs) |dir| self.gpa.free(dir);
        self.gpa.free(self.dirs);
        if (self.pending_notice) |msg| self.gpa.free(msg);
        if (self.cursor) |cursor| ts.ts_query_cursor_delete(cursor);
        if (self.parser) |parser| ts.ts_parser_delete(parser);
        self.* = undefined;
    }

    /// Resolves the installed grammars directory next to `program`, following symlinks.
    /// Returns null if the directory does not exist.
    pub fn defaultDir(arena: Allocator, io: Io, program: []const u8) Allocator.Error!?[]const u8 {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const real = if (Io.Dir.cwd().realPathFile(io, program, &buffer)) |len|
            buffer[0..len]
        else |_|
            program;
        const bin = Io.Dir.path.dirname(real) orelse return null;
        const path = try Io.Dir.path.resolveAlloc(arena, &.{ bin, "..", below_prefix });
        var dir = Io.Dir.cwd().openDir(io, path, .{}) catch return null;
        defer dir.close(io);
        return path;
    }

    /// Returns whether this highlighter already searches the exact `dirs` list.
    pub fn sameDirs(self: *const Languages, dirs: []const []const u8) bool {
        if (self.dirs.len != dirs.len) return false;
        for (self.dirs, dirs) |a, b| {
            if (!mem.eql(u8, a, b)) return false;
        }
        return true;
    }

    /// Returns and clears the most recent load-failure notice, if any.
    /// Caller owns the returned slice and must free it with the allocator passed to `init`.
    pub fn takeNotice(self: *Languages) ?[]u8 {
        const notice = self.pending_notice;
        self.pending_notice = null;
        return notice;
    }

    /// Highlights `code` using the grammar resolved from `language`.
    /// Returns sorted, non-overlapping byte ranges allocated from `arena`,
    /// or an empty slice when `language` has no grammar, fails to load, or `code` is empty.
    pub fn highlight(
        self: *Languages,
        arena: Allocator,
        language: []const u8,
        code: []const u8,
    ) Error![]const Range {
        if (code.len == 0 or code.len > std.math.maxInt(u32)) return &.{};
        const canonical = resolve(language) orelse return &.{};
        if (mem.eql(u8, canonical, "markdown")) return highlightMarkdown(self, arena, code);
        if (!isSafeName(canonical)) return &.{};

        const entry = try self.getOrLoad(canonical);
        const grammar = switch (entry.*) {
            .loaded => |g| g,
            .loading, .missing, .failed => return &.{},
        };
        return self.runQuery(arena, grammar.language, grammar.compiled, code);
    }

    const entries_max = 128;
    var uncached_missing: Entry = .missing;

    const get_or_load_tw = tripwire.Module(enum {
        dupe_key,
        put_entry,
    }, Allocator.Error);

    const open_grammar_tw = tripwire.Module(enum {
        failed_load,
    }, Allocator.Error);

    fn getOrLoad(self: *Languages, canonical: []const u8) Allocator.Error!*Entry {
        if (self.entries.getPtr(canonical)) |existing| return existing;
        const async_enabled = blk: {
            const guard = self.ready.lock(self.io);
            defer guard.unlock(self.io);
            if (guard.value.on_ready == null) break :blk false;
            if (self.entries.count() >= entries_max) return &uncached_missing;
            try guard.value.completed.ensureUnusedCapacity(self.gpa, self.in_flight + 1);
            break :blk true;
        };
        if (async_enabled) {
            const key = try self.gpa.dupe(u8, canonical);
            errdefer self.gpa.free(key);
            const worker_name = try self.gpa.dupe(u8, canonical);
            errdefer self.gpa.free(worker_name);
            try self.entries.put(self.gpa, key, .loading);
            self.in_flight += 1;
            self.group.async(self.io, loadWorker, .{ self, worker_name });
            return self.entries.getPtr(key).?;
        }
        var loaded = try loadFromDirsDetached(self.gpa, self.io, self.dirs, canonical);
        errdefer if (loaded.entry == .loaded) loaded.entry.loaded.deinit(self.gpa);
        if (loaded.notice) |msg| {
            if (self.pending_notice) |old| self.gpa.free(old);
            self.pending_notice = msg;
        }
        if (loaded.entry == .missing and self.entries.count() >= entries_max) return &uncached_missing;
        try get_or_load_tw.check(.dupe_key);
        const key = try self.gpa.dupe(u8, canonical);
        errdefer self.gpa.free(key);
        try get_or_load_tw.check(.put_entry);
        try self.entries.put(self.gpa, key, loaded.entry);
        return self.entries.getPtr(key).?;
    }

    fn loadWorker(self: *Languages, canonical: []u8) void {
        const loaded = loadFromDirsDetached(self.gpa, self.io, self.dirs, canonical) catch LoadResult{
            .entry = .failed,
            .notice = null,
        };
        const cb = blk: {
            const guard = self.ready.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.completed.appendAssumeCapacity(.{
                .canonical = canonical,
                .entry = loaded.entry,
                .notice = loaded.notice,
            });
            break :blk if (guard.value.shutting_down) null else guard.value.on_ready;
        };
        if (cb) |ready| ready.call(ready.ctx);
    }

    fn loadFromDirsDetached(
        gpa: Allocator,
        io: Io,
        dirs: []const []const u8,
        canonical: []const u8,
    ) Allocator.Error!LoadResult {
        for (dirs) |dir| {
            const lib_path = try Io.Dir.path.join(gpa, &.{ dir, canonical, lib_filename });
            defer gpa.free(lib_path);

            Io.Dir.cwd().access(io, lib_path, .{}) catch continue;
            return openGrammarDetached(gpa, io, dir, canonical, lib_path);
        }
        return .{ .entry = .missing };
    }

    fn openGrammarDetached(
        gpa: Allocator,
        io: Io,
        dir: []const u8,
        canonical: []const u8,
        lib_path: []const u8,
    ) Allocator.Error!LoadResult {
        var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = Io.Dir.cwd().realPathFile(io, lib_path, &abs_buf) catch {
            return failedLoad(gpa, canonical, dir, "cannot resolve library path");
        };
        var lib = std.DynLib.open(abs_buf[0..resolved]) catch {
            return failedLoad(gpa, canonical, dir, "cannot load shared library");
        };
        var close_lib = true;
        defer if (close_lib) lib.close();

        var sym_buf: [96]u8 = undefined;
        const sym_name = formatSymbolName(canonical, &sym_buf) orelse {
            return failedLoad(gpa, canonical, dir, "language name too long");
        };
        const lang_fn = lib.lookup(LangFn, sym_name) orelse {
            return failedLoad(gpa, canonical, dir, "missing tree_sitter symbol");
        };
        const lang = lang_fn() orelse {
            return failedLoad(gpa, canonical, dir, "grammar returned null language");
        };

        const query_path = try Io.Dir.path.join(gpa, &.{ dir, canonical, query_filename });
        defer gpa.free(query_path);
        const query_src = Io.Dir.cwd().readFileAlloc(
            io,
            query_path,
            gpa,
            .limited(max_query_bytes),
        ) catch {
            return failedLoad(gpa, canonical, dir, "cannot read highlights.scm");
        };
        defer gpa.free(query_src);

        const compiled = compileQuery(gpa, lang, query_src) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failedLoad(gpa, canonical, dir, "invalid highlights.scm query"),
        };
        close_lib = false;
        return .{ .entry = .{ .loaded = .{ .lib = lib, .language = lang, .compiled = compiled } } };
    }

    fn failedLoad(
        gpa: Allocator,
        canonical: []const u8,
        dir: []const u8,
        reason: []const u8,
    ) Allocator.Error!LoadResult {
        try open_grammar_tw.check(.failed_load);
        return .{
            .entry = .failed,
            .notice = try gpa.print("syntax: failed to load {s} grammar from {s}: {s}", .{ canonical, dir, reason }),
        };
    }

    fn ensureTools(self: *Languages) Error!struct { parser: *ts.TSParser, cursor: *ts.TSQueryCursor } {
        const parser = self.parser orelse blk: {
            const created = ts.ts_parser_new() orelse return error.OutOfMemory;
            self.parser = created;
            break :blk created;
        };
        const cursor = self.cursor orelse blk: {
            const created = ts.ts_query_cursor_new() orelse return error.OutOfMemory;
            self.cursor = created;
            break :blk created;
        };
        return .{ .parser = parser, .cursor = cursor };
    }

    fn runQuery(
        self: *Languages,
        arena: Allocator,
        lang: *const ts.TSLanguage,
        compiled: CompiledQuery,
        code: []const u8,
    ) Error![]const Range {
        const tools = try self.ensureTools();
        if (!ts.ts_parser_set_language(tools.parser, lang)) return error.ParserLanguage;

        const tree = ts.ts_parser_parse_string(
            tools.parser,
            null,
            code.ptr,
            @intCast(code.len),
        ) orelse return &.{};
        defer ts.ts_tree_delete(tree);

        var raw: std.ArrayList(RawCapture) = .empty;
        defer raw.deinit(self.gpa);

        try collectCaptures(self.gpa, tools.cursor, compiled, tree, code, &raw);
        if (raw.items.len == 0) return &.{};

        return flattenCaptures(self.gpa, arena, raw.items);
    }

    fn highlightQuery(
        self: *Languages,
        arena: Allocator,
        language: []const u8,
        query_src: []const u8,
        code: []const u8,
    ) Error![]const Range {
        if (code.len == 0 or code.len > std.math.maxInt(u32)) return &.{};
        const canonical = resolve(language) orelse return &.{};
        const entry = try self.getOrLoad(canonical);
        const grammar = switch (entry.*) {
            .loaded => |g| g,
            .loading, .missing, .failed => return &.{},
        };
        const compiled = try compileQuery(self.gpa, grammar.language, query_src);
        defer compiled.deinit(self.gpa);
        return self.runQuery(arena, grammar.language, compiled, code);
    }
};

/// Resolves a file extension, path, filename, Markdown info string, or MIME type
/// to a canonical lowercase language name, or null for plain text and empty input.
pub fn resolve(hint: []const u8) ?[]const u8 {
    const token = extractToken(hint);
    if (token.len == 0) return null;

    var lower_buf: [64]u8 = undefined;
    if (isMimeHint(token)) {
        const lower = toLowerBuf(token, &lower_buf) orelse return null;
        return mime_map.get(lower);
    }

    const base = basenameOf(token);
    if (base.len == 0) return null;
    if (toLowerBuf(base, &lower_buf)) |lower| {
        if (plain_names.has(lower)) return null;
        if (alias_map.get(lower)) |canonical| return canonical;
    }

    if (mem.findScalarLast(u8, base, '.')) |dot| {
        const ext = base[dot + 1 ..];
        if (ext.len == 0) return null;
        if (toLowerBuf(ext, &lower_buf)) |lower| {
            if (plain_names.has(lower)) return null;
            if (alias_map.get(lower)) |canonical| return canonical;
        }
        return if (isLowerIdent(ext)) ext else null;
    }

    return if (isLowerIdent(base)) base else null;
}

fn isSafeName(name: []const u8) bool {
    return name.len > 0 and name.len <= 64 and isLowerIdent(name);
}

fn formatSymbolName(canonical: []const u8, buf: *[96]u8) ?[:0]const u8 {
    const prefix = "tree_sitter_";
    if (prefix.len + canonical.len + 1 > buf.len) return null;
    @memcpy(buf[0..prefix.len], prefix);
    for (canonical, 0..) |byte, idx| {
        buf[prefix.len + idx] = if (byte == '-') '_' else byte;
    }
    buf[prefix.len + canonical.len] = 0;
    return buf[0 .. prefix.len + canonical.len :0];
}

fn compileQuery(gpa: Allocator, lang: *const ts.TSLanguage, source: []const u8) Error!CompiledQuery {
    var err_offset: u32 = 0;
    var err_type: ts.TSQueryError = ts.TSQueryErrorNone;
    const query = ts.ts_query_new(
        lang,
        source.ptr,
        @intCast(source.len),
        &err_offset,
        &err_type,
    ) orelse return error.InvalidQuery;
    errdefer ts.ts_query_delete(query);

    const capture_count = ts.ts_query_capture_count(query);
    const capture_kinds = try gpa.alloc(?Kind, capture_count);
    errdefer gpa.free(capture_kinds);

    for (0..capture_count) |index| {
        var name_len: u32 = 0;
        const ptr = ts.ts_query_capture_name_for_id(query, @intCast(index), &name_len);
        const name = if (name_len > 0) ptr[0..name_len] else "";
        capture_kinds[index] = kindForCapture(name);
    }

    const pattern_count = ts.ts_query_pattern_count(query);
    for (0..pattern_count) |pattern| {
        if (!patternPredicatesSupported(query, @intCast(pattern))) {
            ts.ts_query_disable_pattern(query, @intCast(pattern));
        }
    }

    return .{ .query = query, .capture_kinds = capture_kinds };
}

fn kindForCapture(name: []const u8) ?Kind {
    const base = if (mem.findScalar(u8, name, '.')) |dot| name[0..dot] else name;
    return capture_kind_map.get(base);
}

fn queryString(query: *const ts.TSQuery, id: u32) []const u8 {
    var length: u32 = 0;
    const ptr = ts.ts_query_string_value_for_id(query, id, &length);
    return if (length > 0) ptr[0..length] else "";
}

fn patternPredicatesSupported(query: *const ts.TSQuery, pattern: u32) bool {
    var step_count: u32 = 0;
    const ptr = ts.ts_query_predicates_for_pattern(query, pattern, &step_count);
    if (step_count == 0) return true;

    const steps = ptr[0..step_count];
    var start: u32 = 0;
    for (steps, 0..) |step, index| {
        if (step.type != ts.TSQueryPredicateStepTypeDone) continue;
        if (!predicateSupported(query, steps[start..index])) return false;
        start = @intCast(index + 1);
    }
    return start == step_count;
}

fn predicateSupported(query: *const ts.TSQuery, pred: []const ts.TSQueryPredicateStep) bool {
    if (pred.len < 2) return false;
    if (pred[0].type != ts.TSQueryPredicateStepTypeString) return false;
    const name = queryString(query, pred[0].value_id);
    if (mem.eql(u8, name, "set!")) return true;

    if (pred.len < 3) return false;
    if (pred[1].type != ts.TSQueryPredicateStepTypeCapture) return false;

    const op = predicate_ops.get(name) orelse return false;
    switch (op) {
        .eq, .not_eq => {
            if (pred.len != 3) return false;
            return pred[2].type == ts.TSQueryPredicateStepTypeString or
                pred[2].type == ts.TSQueryPredicateStepTypeCapture;
        },
        .any_of => {
            for (pred[2..]) |arg| {
                if (arg.type != ts.TSQueryPredicateStepTypeString) return false;
            }
            return true;
        },
    }
}

fn collectCaptures(
    gpa: Allocator,
    cursor: *ts.TSQueryCursor,
    compiled: CompiledQuery,
    tree: *const ts.TSTree,
    code: []const u8,
    raw: *std.ArrayList(RawCapture),
) Error!void {
    ts.ts_query_cursor_exec(cursor, compiled.query, ts.ts_tree_root_node(tree));
    var match: ts.TSQueryMatch = undefined;
    var order: u32 = 0;

    while (ts.ts_query_cursor_next_match(cursor, &match)) {
        if (match.capture_count == 0) continue;
        const captures = match.captures[0..match.capture_count];
        if (!matchPassesPredicates(compiled.query, match.pattern_index, captures, code)) continue;

        for (captures) |capture| {
            const kind = compiled.capture_kinds[capture.index] orelse continue;
            const start = ts.ts_node_start_byte(capture.node);
            const end = ts.ts_node_end_byte(capture.node);
            if (start >= end or end > code.len) continue;
            try raw.append(gpa, .{
                .start = start,
                .end = end,
                .pattern = match.pattern_index,
                .order = order,
                .kind = kind,
            });
            order += 1;
        }
    }
}

fn matchPassesPredicates(
    query: *const ts.TSQuery,
    pattern: u16,
    captures: []const ts.TSQueryCapture,
    code: []const u8,
) bool {
    var step_count: u32 = 0;
    const ptr = ts.ts_query_predicates_for_pattern(query, pattern, &step_count);
    if (step_count == 0) return true;

    const steps = ptr[0..step_count];
    var start: u32 = 0;
    for (steps, 0..) |step, index| {
        if (step.type != ts.TSQueryPredicateStepTypeDone) continue;
        if (!evalPredicate(query, steps[start..index], captures, code)) return false;
        start = @intCast(index + 1);
    }
    return true;
}

fn evalPredicate(
    query: *const ts.TSQuery,
    pred: []const ts.TSQueryPredicateStep,
    captures: []const ts.TSQueryCapture,
    code: []const u8,
) bool {
    assert(pred.len >= 2);
    const name = queryString(query, pred[0].value_id);
    if (mem.eql(u8, name, "set!")) return true;
    assert(pred.len >= 3);
    const op = predicate_ops.get(name).?;
    const capture_id = pred[1].value_id;

    switch (op) {
        .eq, .not_eq => {
            if (pred[2].type == ts.TSQueryPredicateStepTypeCapture) {
                const lhs = firstCaptureText(captures, capture_id, code) orelse return false;
                const rhs = firstCaptureText(captures, pred[2].value_id, code) orelse return false;
                const equal = mem.eql(u8, lhs, rhs);
                return if (op == .eq) equal else !equal;
            }
            const literal = queryString(query, pred[2].value_id);
            return evalCaptureAgainstLiteral(captures, capture_id, literal, op == .eq, code);
        },
        .any_of => return evalCaptureAnyOf(query, captures, capture_id, pred[2..], code),
    }
}

fn evalCaptureAgainstLiteral(
    captures: []const ts.TSQueryCapture,
    capture_id: u32,
    literal: []const u8,
    want_equal: bool,
    code: []const u8,
) bool {
    var found: u32 = 0;
    for (captures) |capture| {
        if (capture.index != capture_id) continue;
        found += 1;
        const equal = mem.eql(u8, nodeSlice(capture.node, code), literal);
        if (equal != want_equal) return false;
    }
    return found > 0;
}

fn evalCaptureAnyOf(
    query: *const ts.TSQuery,
    captures: []const ts.TSQueryCapture,
    capture_id: u32,
    candidates: []const ts.TSQueryPredicateStep,
    code: []const u8,
) bool {
    var found: u32 = 0;
    for (captures) |capture| {
        if (capture.index != capture_id) continue;
        found += 1;
        const text = nodeSlice(capture.node, code);
        var matched = false;
        for (candidates) |candidate| {
            if (mem.eql(u8, text, queryString(query, candidate.value_id))) {
                matched = true;
                break;
            }
        }
        if (!matched) return false;
    }
    return found > 0;
}

fn firstCaptureText(
    captures: []const ts.TSQueryCapture,
    capture_id: u32,
    code: []const u8,
) ?[]const u8 {
    for (captures) |capture| {
        if (capture.index == capture_id) return nodeSlice(capture.node, code);
    }
    return null;
}

fn nodeSlice(node: ts.TSNode, code: []const u8) []const u8 {
    const start = ts.ts_node_start_byte(node);
    const end = ts.ts_node_end_byte(node);
    if (start >= end or end > code.len) return "";
    return code[start..end];
}

fn highlightMarkdown(langs: *Languages, arena: Allocator, code: []const u8) Error![]const Range {
    if (code.len == 0 or code.len > std.math.maxInt(u32) / 4) return &.{};
    const document = try markdown.parse(arena, code, .{ .sources = true });
    var raw: std.ArrayList(RawCapture) = .empty;
    var order: u32 = 0;
    try collectMarkdownBlocks(langs, arena, code, document.blocks, document.starts, &raw, &order);
    if (raw.items.len == 0) return &.{};
    return flattenCaptures(arena, arena, raw.items);
}

fn pushRawRange(
    arena: Allocator,
    raw: *std.ArrayList(RawCapture),
    order: *u32,
    start: usize,
    end: usize,
    kind: Kind,
    limit: usize,
) Allocator.Error!void {
    const s = @min(start, limit);
    const e = @min(end, limit);
    if (s >= e) return;
    try raw.append(arena, .{ .start = @intCast(s), .end = @intCast(e), .kind = kind, .pattern = 0, .order = order.* });
    order.* += 1;
}

fn collectMarkdownBlocks(
    langs: *Languages,
    arena: Allocator,
    code: []const u8,
    blocks: []const markdown.Block,
    starts: ?[]const usize,
    raw: *std.ArrayList(RawCapture),
    order: *u32,
) Error!void {
    for (blocks, 0..) |block, idx| {
        switch (block) {
            .heading => |h| {
                const start = if (starts) |s| s[idx] else (inlinesSpan(h.content) orelse continue).start;
                const end = mem.findScalarPos(u8, code, start, '\n') orelse code.len;
                try pushRawRange(arena, raw, order, start, end, .keyword, code.len);
            },
            .paragraph => |inlines| try collectMarkdownInlines(arena, code, inlines, raw, order),
            .quote => |inner| try collectMarkdownBlocks(langs, arena, code, inner, null, raw, order),
            .list => |list| {
                for (list.items) |item| {
                    try collectMarkdownBlocks(langs, arena, code, item, null, raw, order);
                }
            },
            .table => |table| {
                for (table.head) |cell| try collectMarkdownInlines(arena, code, cell, raw, order);
                for (table.rows) |row| {
                    for (row) |cell| try collectMarkdownInlines(arena, code, cell, raw, order);
                }
            },
            .code => |block_code| try collectMarkdownCode(langs, arena, code, block_code, raw, order),
            .rule => {},
        }
    }
}

fn collectMarkdownCode(
    langs: *Languages,
    arena: Allocator,
    code: []const u8,
    block: markdown.Block.Code,
    raw: *std.ArrayList(RawCapture),
    order: *u32,
) Error!void {
    if (textSpan(block.info)) |info_span| {
        try pushRawRange(arena, raw, order, info_span.start, info_span.end, .comment, code.len);
    }
    const info = block.info.text;
    const nested = info.len > 0 and !mem.eql(u8, resolve(info) orelse "", "markdown");
    if (nested and block.text.text.len > 0 and block.text.pieces.len > 0) {
        const inner = langs.highlight(arena, info, block.text.text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidQuery, error.ParserLanguage => &.{},
        };
        if (inner.len > 0) {
            for (inner) |r| {
                const s = block.text.startOf(r.start);
                const e = block.text.endOf(r.end);
                try pushRawRange(arena, raw, order, s, e, r.kind, code.len);
            }
            return;
        }
    }
    for (block.text.pieces) |piece| {
        try pushRawRange(arena, raw, order, piece.src.start, piece.src.end, .string, code.len);
    }
}

fn collectMarkdownInlines(
    arena: Allocator,
    code: []const u8,
    inlines: []const markdown.Inline,
    raw: *std.ArrayList(RawCapture),
    order: *u32,
) Allocator.Error!void {
    for (inlines) |item| {
        switch (item) {
            .code => |t| {
                const span = textSpan(t) orelse continue;
                const s = if (span.start > 0 and code[span.start - 1] == '`') span.start - 1 else span.start;
                const e = if (span.end < code.len and code[span.end] == '`') span.end + 1 else span.end;
                try pushRawRange(arena, raw, order, s, e, .string, code.len);
            },
            .strong => |children| {
                if (inlinesSpan(children)) |span| {
                    try pushRawRange(arena, raw, order, span.start, span.end, .keyword, code.len);
                }
                try collectMarkdownInlines(arena, code, children, raw, order);
            },
            .emphasis => |children| {
                if (inlinesSpan(children)) |span| {
                    try pushRawRange(arena, raw, order, span.start, span.end, .type, code.len);
                }
                try collectMarkdownInlines(arena, code, children, raw, order);
            },
            .strike => |children| {
                if (inlinesSpan(children)) |span| {
                    try pushRawRange(arena, raw, order, span.start, span.end, .comment, code.len);
                }
                try collectMarkdownInlines(arena, code, children, raw, order);
            },
            .link, .image => |link| {
                if (inlinesSpan(link.content)) |span| {
                    try pushRawRange(arena, raw, order, span.start, span.end, .function, code.len);
                }
                try collectMarkdownInlines(arena, code, link.content, raw, order);
            },
            .text, .soft_break, .hard_break => {},
        }
    }
}

fn textSpan(text: md_source.Text) ?md_source.Span {
    if (text.pieces.len == 0) return null;
    return .{
        .start = text.pieces[0].src.start,
        .end = text.pieces[text.pieces.len - 1].src.end,
    };
}

fn inlinesSpan(inlines: []const markdown.Inline) ?md_source.Span {
    var start: ?u32 = null;
    var end: u32 = 0;
    for (inlines) |item| {
        const span: ?md_source.Span = switch (item) {
            .text, .code => |t| textSpan(t),
            .strong, .emphasis, .strike => |children| inlinesSpan(children),
            .link, .image => |link| inlinesSpan(link.content),
            .soft_break, .hard_break => |s| if (s.start < s.end) s else null,
        };
        if (span) |s| {
            start = if (start) |cur| @min(cur, s.start) else s.start;
            end = @max(end, s.end);
        }
    }
    return if (start) |s| .{ .start = s, .end = end } else null;
}

fn flattenCaptures(gpa: Allocator, arena: Allocator, raw: []RawCapture) Error![]const Range {
    mem.sort(RawCapture, raw, {}, RawCapture.lessThan);

    var stack: std.ArrayList(ActiveSpan) = .empty;
    defer stack.deinit(gpa);

    var out: std.ArrayList(Range) = .empty;
    try out.ensureTotalCapacity(arena, raw.len);

    var cursor: u32 = 0;
    for (raw) |cap| {
        while (stack.items.len > 0 and stack.items[stack.items.len - 1].end <= cap.start) {
            const top = stack.pop().?;
            try emitRange(arena, &out, cursor, top.end, top.kind);
            if (cursor < top.end) cursor = top.end;
        }
        if (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            try emitRange(arena, &out, cursor, cap.start, top.kind);
            cursor = cap.start;
            while (stack.items.len > 0 and stack.items[stack.items.len - 1].end <= cap.end) {
                _ = stack.pop();
            }
            try stack.append(gpa, .{ .end = cap.end, .kind = cap.kind });
        } else {
            cursor = cap.start;
            try stack.append(gpa, .{ .end = cap.end, .kind = cap.kind });
        }
    }

    while (stack.pop()) |top| {
        try emitRange(arena, &out, cursor, top.end, top.kind);
        if (cursor < top.end) cursor = top.end;
    }

    return out.items;
}

fn emitRange(
    arena: Allocator,
    out: *std.ArrayList(Range),
    start: u32,
    end: u32,
    kind: Kind,
) Allocator.Error!void {
    if (start >= end) return;
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        assert(last.end <= start);
        if (last.end == start and last.kind == kind) {
            last.end = end;
            return;
        }
    }
    try out.append(arena, .{ .start = start, .end = end, .kind = kind });
}

fn extractToken(hint: []const u8) []const u8 {
    const trimmed = mem.trim(u8, hint, " \t\r\n");
    const before_semi = if (mem.findScalar(u8, trimmed, ';')) |semi|
        mem.trimEnd(u8, trimmed[0..semi], " \t")
    else
        trimmed;
    const end = mem.findAny(u8, before_semi, " \t\r\n") orelse before_semi.len;
    return before_semi[0..end];
}

fn isMimeHint(token: []const u8) bool {
    if (token.len >= 5 and std.ascii.eqlIgnoreCase(token[0..5], "text/")) return true;
    if (token.len >= 12 and std.ascii.eqlIgnoreCase(token[0..12], "application/")) return true;
    return false;
}

fn basenameOf(path: []const u8) []const u8 {
    return if (mem.findScalarLast(u8, path, '/')) |slash| path[slash + 1 ..] else path;
}

fn toLowerBuf(text: []const u8, buf: *[64]u8) ?[]const u8 {
    if (text.len > buf.len) return null;
    return std.ascii.lowerString(buf, text);
}

fn isLowerIdent(text: []const u8) bool {
    if (text.len == 0) return false;
    if (text[0] < 'a' or text[0] > 'z') return false;
    for (text[1..]) |byte| {
        const lower = byte >= 'a' and byte <= 'z';
        const digit = byte >= '0' and byte <= '9';
        if (!lower and !digit and byte != '_' and byte != '-') return false;
    }
    return true;
}

fn testLanguages(io: Io) !Languages {
    return Languages.init(testing.allocator, io, &.{helpers.grammars_dir});
}

fn expectValidRanges(code: []const u8, ranges: []const Range) !void {
    var prev_end: usize = 0;
    for (ranges) |range| {
        try testing.expect(range.start < range.end);
        try testing.expect(range.end <= code.len);
        try testing.expect(prev_end <= range.start);
        prev_end = range.end;
    }
}

fn expectTokenKind(code: []const u8, ranges: []const Range, token: []const u8, kind: Kind) !void {
    for (ranges) |range| {
        if (range.kind == kind and mem.eql(u8, code[range.start..range.end], token)) {
            return;
        }
    }
    return error.TestExpectedEqual;
}

fn hasTokenKind(code: []const u8, ranges: []const Range, token: []const u8, kind: Kind) bool {
    for (ranges) |range| {
        if (range.kind == kind and mem.eql(u8, code[range.start..range.end], token)) {
            return true;
        }
    }
    return false;
}

test "syntax: bundled grammars highlight expected token kinds" {
    var languages = try testLanguages(testing.io);
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const Token = struct { []const u8, Kind };
    const Case = struct {
        hint: []const u8,
        code: []const u8,
        want: []const Token,
        absent: []const Token = &.{},
    };
    const cases = [_]Case{
        .{
            .hint = "bash",
            .code =
            \\# greet
            \\if true; then
            \\  echo -n "hello" 2>/dev/null | cat
            \\fi
            ,
            .want = &.{
                .{ "# greet", .comment }, .{ "if", .keyword },       .{ "then", .keyword }, .{ "fi", .keyword },
                .{ "echo", .function },   .{ "\"hello\"", .string }, .{ "2", .number },     .{ ">", .operator },
                .{ "|", .operator },
            },
            // Bash highlights.scm uses #match? for flags starting with "-"; skipped safely.
            .absent = &.{.{ "-n", .number }},
        },
        .{
            .hint = "application/json",
            .code = "{\"name\": \"jig\", \"count\": 42, \"ok\": true, \"empty\": null}",
            .want = &.{
                .{ "\"name\"", .string }, .{ "\"jig\"", .string }, .{ "42", .number },
                .{ "true", .number },     .{ "null", .number },
            },
        },
        .{
            .hint = "js",
            .code =
            \\// add numbers
            \\function add(a, b) {
            \\  const msg = `hi ${a + 1}`;
            \\  return msg;
            \\}
            ,
            .want = &.{
                .{ "// add numbers", .comment }, .{ "function", .keyword }, .{ "add", .function },
                .{ "const", .keyword },          .{ "return", .keyword },   .{ "1", .number },
                .{ "+", .operator },             .{ "${", .punctuation },   .{ "`hi ", .string },
            },
        },
        .{
            .hint = "lua",
            .code =
            \\-- greet user
            \\local function greet(name)
            \\  if name == "jig" then
            \\    print(42, true)
            \\  end
            \\  return name
            \\end
            ,
            .want = &.{
                .{ "-- greet user", .comment }, .{ "local", .keyword },  .{ "function", .keyword },
                .{ "if", .keyword },            .{ "then", .keyword },   .{ "return", .keyword },
                .{ "greet", .function },        .{ "print", .function }, .{ "\"jig\"", .string },
                .{ "42", .number },             .{ "true", .number },    .{ "==", .operator },
                .{ ",", .punctuation },
            },
        },
        .{
            .hint = "src/math.zig",
            .code =
            \\// add two numbers
            \\pub fn add(a: u32, b: u32) u32 {
            \\    const label = "sum";
            \\    _ = label;
            \\    return a + b + 1;
            \\}
            ,
            .want = &.{
                .{ "// add two numbers", .comment }, .{ "pub", .keyword },    .{ "fn", .keyword },
                .{ "add", .function },               .{ "u32", .type },       .{ "const", .keyword },
                .{ "\"sum\"", .string },             .{ "return", .keyword }, .{ "1", .number },
            },
        },
    };
    for (cases) |case| {
        const ranges = try languages.highlight(arena_state.allocator(), case.hint, case.code);
        try testing.expectEqual(null, languages.takeNotice());
        try expectValidRanges(case.code, ranges);
        for (case.want) |tok| try expectTokenKind(case.code, ranges, tok[0], tok[1]);
        for (case.absent) |tok| try testing.expect(!hasTokenKind(case.code, ranges, tok[0], tok[1]));
    }
}

test "syntax: grammars load lazily and later overlapping patterns win" {
    var languages = try testLanguages(testing.io);
    defer languages.deinit();

    try testing.expectEqual(@as(usize, 0), languages.entries.count());

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    _ = try languages.highlight(arena_state.allocator(), "json", "{\"a\": 1}");
    try testing.expectEqual(@as(usize, 1), languages.entries.count());

    try testing.expect((try languages.highlight(arena_state.allocator(), "lua", "return 1")).len > 0);
    try testing.expect((try languages.highlight(arena_state.allocator(), "js", "return 1;")).len > 0);
    try testing.expect((try languages.highlight(arena_state.allocator(), "sh", "echo hi")).len > 0);

    const query =
        \\(identifier) @string
        \\(identifier) @keyword
    ;
    const code = "local x = 1";
    const ranges = try languages.highlightQuery(arena_state.allocator(), "lua", query, code);
    try expectValidRanges(code, ranges);
    try expectTokenKind(code, ranges, "x", .keyword);
    try testing.expect(!hasTokenKind(code, ranges, "x", .string));
}

test "syntax: missing grammar gives empty ranges with no notice and broken grammar gives one notice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // First dir overrides json with a custom query and holds a broken grammar.
    try tmp.dir.createDirPath(testing.io, "override/json");
    try tmp.dir.createDirPath(testing.io, "override/broken");
    const src_json_lib = try Io.Dir.path.join(arena, &.{ helpers.grammars_dir, "json", lib_filename });
    const override_root = try tmp.dir.realPathFileAlloc(testing.io, "override", arena);
    const dst_json_lib = try Io.Dir.path.join(arena, &.{ override_root, "json", lib_filename });
    try Io.Dir.cwd().copyFile(src_json_lib, Io.Dir.cwd(), dst_json_lib, testing.io, .{});
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "override/json/highlights.scm",
        .data = "(number) @keyword\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "override/broken/" ++ lib_filename,
        .data = "not a valid shared library",
    });

    var languages: Languages = try .init(testing.allocator, testing.io, &.{
        override_root,
        helpers.grammars_dir,
    });
    defer languages.deinit();

    // Earlier directory wins over later directory.
    const json_ranges = try languages.highlight(arena, "json", "42");
    try expectTokenKind("42", json_ranges, "42", .keyword);
    try testing.expectEqual(null, languages.takeNotice());

    // Missing grammar returns empty ranges and no notice.
    try testing.expectEqual(@as(usize, 0), (try languages.highlight(arena, "gleam", "pub fn main() {}")).len);
    try testing.expectEqual(null, languages.takeNotice());
    try testing.expectEqual(@as(usize, 0), (try languages.highlight(arena, "text/plain", "hello")).len);
    try testing.expectEqual(@as(usize, 0), (try languages.highlight(arena, "", "return 1")).len);
    try testing.expectEqual(@as(usize, 0), (try languages.highlight(arena, "lua", "")).len);

    // Broken shared library produces one notice and caches failure so retries stay quiet.
    try testing.expectEqual(@as(usize, 0), (try languages.highlight(arena, "broken", "hello")).len);
    const first_notice = languages.takeNotice() orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(first_notice);
    try testing.expect(mem.find(u8, first_notice, "broken") != null);

    try testing.expectEqual(@as(usize, 0), (try languages.highlight(arena, "broken", "hello")).len);
    try testing.expectEqual(null, languages.takeNotice());
}

test "syntax: defaultDir locates share/jig/grammars next to bin/jig" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(testing.io, "bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/jig", .data = "" });
    const bin_jig = try tmp.dir.realPathFileAlloc(testing.io, "bin/jig", arena);

    try testing.expectEqual(null, try Languages.defaultDir(arena, testing.io, bin_jig));

    try tmp.dir.createDirPath(testing.io, below_prefix);
    const found = (try Languages.defaultDir(arena, testing.io, bin_jig)) orelse return error.TestUnexpectedResult;
    try testing.expectStringEndsWith(found, below_prefix);
}

test "syntax: #match? and unknown predicates are skipped without failing" {
    var languages = try testLanguages(testing.io);
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const query =
        \\((identifier) @constant (#match? @constant "^[A-Z]+$"))
        \\((identifier) @type (#lua-match? @type "^[A-Z]"))
        \\((identifier) @operator (#custom-pred? @operator "FOO"))
        \\(number) @number
    ;
    const code = "local FOO = 7";
    const ranges = try languages.highlightQuery(arena_state.allocator(), "lua", query, code);
    try expectValidRanges(code, ranges);
    try expectTokenKind(code, ranges, "7", .number);
    try testing.expect(!hasTokenKind(code, ranges, "FOO", .number));
    try testing.expect(!hasTokenKind(code, ranges, "FOO", .type));
    try testing.expect(!hasTokenKind(code, ranges, "FOO", .operator));
}

test "syntax: #eq?, #not-eq?, and #any-of? predicates filter captures" {
    var languages = try testLanguages(testing.io);
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    {
        const query = "((identifier) @keyword (#eq? @keyword \"special\"))";
        const code = "local special = normal";
        const ranges = try languages.highlightQuery(arena_state.allocator(), "lua", query, code);
        try expectValidRanges(code, ranges);
        try expectTokenKind(code, ranges, "special", .keyword);
        try testing.expect(!hasTokenKind(code, ranges, "normal", .keyword));
    }

    {
        const query =
            \\(assignment_statement
            \\  (variable_list name: (identifier) @type)
            \\  (expression_list value: (identifier) @rhs)
            \\  (#eq? @type @rhs))
        ;
        const code = "a = a\nb = c";
        const ranges = try languages.highlightQuery(arena_state.allocator(), "lua", query, code);
        try expectValidRanges(code, ranges);
        try expectTokenKind(code, ranges, "a", .type);
        try testing.expect(!hasTokenKind(code, ranges, "b", .type));
    }

    {
        const query = "((identifier) @function (#not-eq? @function \"skip\"))";
        const code = "local keep = skip";
        const ranges = try languages.highlightQuery(arena_state.allocator(), "lua", query, code);
        try expectValidRanges(code, ranges);
        try expectTokenKind(code, ranges, "keep", .function);
        try testing.expect(!hasTokenKind(code, ranges, "skip", .function));
    }

    {
        const query =
            \\(assignment_statement
            \\  (variable_list name: (identifier) @type)
            \\  (expression_list value: (identifier) @rhs)
            \\  (#not-eq? @type @rhs))
        ;
        const code = "same = same\nleft = right";
        const ranges = try languages.highlightQuery(arena_state.allocator(), "lua", query, code);
        try expectValidRanges(code, ranges);
        try expectTokenKind(code, ranges, "left", .type);
        try testing.expect(!hasTokenKind(code, ranges, "same", .type));
    }

    {
        const query = "((identifier) @function (#any-of? @function \"alpha\" \"beta\"))";
        const code = "local alpha = beta + gamma";
        const ranges = try languages.highlightQuery(arena_state.allocator(), "lua", query, code);
        try expectValidRanges(code, ranges);
        try expectTokenKind(code, ranges, "alpha", .function);
        try expectTokenKind(code, ranges, "beta", .function);
        try testing.expect(!hasTokenKind(code, ranges, "gamma", .function));
    }
}

test "syntax: resolve maps aliases, filenames, and MIME types" {
    try testing.expectEqualStrings("bash", resolve("bash").?);
    try testing.expectEqualStrings("bash", resolve("sh").?);
    try testing.expectEqualStrings("bash", resolve("shell").?);
    try testing.expectEqualStrings("bash", resolve("zsh").?);
    try testing.expectEqualStrings("bash", resolve("text/x-shellscript").?);
    try testing.expectEqualStrings("bash", resolve("application/x-sh").?);
    try testing.expectEqualStrings("bash", resolve("scripts/deploy.sh").?);

    try testing.expectEqualStrings("json", resolve("json").?);
    try testing.expectEqualStrings("json", resolve("jsonc").?);
    try testing.expectEqualStrings("json", resolve("application/json").?);
    try testing.expectEqualStrings("json", resolve("JSON").?);

    try testing.expectEqualStrings("javascript", resolve("javascript").?);
    try testing.expectEqualStrings("javascript", resolve("js").?);
    try testing.expectEqualStrings("javascript", resolve("mjs").?);
    try testing.expectEqualStrings("javascript", resolve("cjs").?);
    try testing.expectEqualStrings("javascript", resolve("jsx").?);
    try testing.expectEqualStrings("javascript", resolve("text/javascript").?);
    try testing.expectEqualStrings("javascript", resolve("application/javascript").?);
    try testing.expectEqualStrings("javascript", resolve("text/javascript; charset=utf-8").?);

    try testing.expectEqualStrings("lua", resolve("lua").?);
    try testing.expectEqualStrings("lua", resolve("text/x-lua").?);
    try testing.expectEqualStrings("lua", resolve("application/x-lua").?);
    try testing.expectEqualStrings("lua", resolve("  lua title=init  ").?);

    try testing.expectEqualStrings("ruby", resolve("rb").?);
    try testing.expectEqualStrings("python", resolve("py").?);
    try testing.expectEqualStrings("python", resolve("text/x-python").?);
    try testing.expectEqualStrings("typescript", resolve("ts").?);
    try testing.expectEqualStrings("tsx", resolve("tsx").?);
    try testing.expectEqualStrings("c", resolve("h").?);
    try testing.expectEqualStrings("rust", resolve("rs").?);
    try testing.expectEqualStrings("go", resolve("go").?);
    try testing.expectEqualStrings("zig", resolve("zig").?);
    try testing.expectEqualStrings("yaml", resolve("yml").?);
    try testing.expectEqualStrings("make", resolve("Makefile").?);
    try testing.expectEqualStrings("make", resolve("dir/makefile").?);
    try testing.expectEqualStrings("dockerfile", resolve("Dockerfile").?);
    try testing.expectEqualStrings("gleam", resolve("gleam").?);

    try testing.expectEqual(null, resolve("text/plain"));
    try testing.expectEqual(null, resolve("application/octet-stream"));
    try testing.expectEqual(null, resolve("txt"));
    try testing.expectEqual(null, resolve("notes.txt"));
    try testing.expectEqual(null, resolve(""));
    try testing.expectEqual(null, resolve("   "));
}

test "markdown source highlighting colors headings, inline code, links, and fenced lua blocks" {
    var languages: Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const doc =
        \\# Title
        \\
        \\Use `code` and [link](https://example.com) with *em*.
        \\
        \\```lua
        \\local x = 1
        \\```
    ;
    const ranges = try languages.highlight(arena_state.allocator(), "md", doc);
    var saw_heading = false;
    var saw_code = false;
    var saw_link = false;
    var saw_lua_kw = false;
    for (ranges) |r| {
        const slice = doc[r.start..r.end];
        if (mem.eql(u8, slice, "# Title") and r.kind == .keyword) saw_heading = true;
        if (mem.eql(u8, slice, "`code`") and r.kind == .string) saw_code = true;
        if (mem.eql(u8, slice, "link") and r.kind == .function) saw_link = true;
        if (mem.eql(u8, slice, "local") and r.kind == .keyword) saw_lua_kw = true;
    }
    try testing.expect(saw_heading);
    try testing.expect(saw_code);
    try testing.expect(saw_link);
    try testing.expect(saw_lua_kw);
}

test "bundled grammars highlight tokens" {
    var languages: Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { lang: []const u8, code: []const u8, token: []const u8, kind: Kind }{
        .{ .lang = "rs", .code = "pub fn main() { let s = \"hi\"; }", .token = "fn", .kind = .keyword },
        .{ .lang = "go", .code = "package main\nfunc main() { _ = \"hi\" }", .token = "func", .kind = .keyword },
        .{ .lang = "py", .code = "def greet(name):\n    return \"hi\"", .token = "def", .kind = .keyword },
        .{ .lang = "html", .code = "<div class=\"hero\">hi</div>", .token = "div", .kind = .keyword },
        .{
            .lang = "ts",
            .code = "interface Box { x: number }\nconst s = \"hi\";",
            .token = "interface",
            .kind = .keyword,
        },
        .{
            .lang = "ts",
            .code = "interface Box { x: number }\nconst s = \"hi\";",
            .token = "\"hi\"",
            .kind = .string,
        },
        .{
            .lang = "tsx",
            .code = "export function App() { return <div id=\"a\">hi</div>; }",
            .token = "export",
            .kind = .keyword,
        },
        .{ .lang = "c", .code = "int main(void) { return 0; }", .token = "return", .kind = .keyword },
        .{ .lang = "cpp", .code = "class Box { public: int x; };", .token = "class", .kind = .keyword },
        .{ .lang = "css", .code = "a::after { content: \"hi\"; }", .token = "\"hi\"", .kind = .string },
        .{ .lang = "java", .code = "class A { void f() { return; } }", .token = "return", .kind = .keyword },
        .{ .lang = "md", .code = "# Title\n\nText.\n", .token = "# Title", .kind = .keyword },
        .{ .lang = "rb", .code = "def greet\n  \"hi\"\nend", .token = "def", .kind = .keyword },
        .{ .lang = "sql", .code = "SELECT id FROM users;", .token = "SELECT", .kind = .keyword },
        .{ .lang = "toml", .code = "name = \"jig\"", .token = "\"jig\"", .kind = .string },
        .{ .lang = "yaml", .code = "name: \"jig\"", .token = "\"jig\"", .kind = .string },
    };
    for (cases) |case| {
        const ranges = try languages.highlight(arena, case.lang, case.code);
        try testing.expectEqual(@as(?[]u8, null), languages.takeNotice());
        var found = false;
        for (ranges) |r| {
            if (mem.eql(u8, case.code[r.start..r.end], case.token) and r.kind == case.kind) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "syntax: async loading returns empty on first call and highlights after drainReady" {
    var languages: Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    const Signaler = struct {
        const Self = @This();
        io: Io,
        event: Io.Event = .unset,

        fn onReady(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.event.set(self.io);
        }
    };
    var signaler: Signaler = .{ .io = testing.io };
    languages.enableAsync(.{ .ctx = &signaler, .call = Signaler.onReady });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // First call queues background load and returns empty without blocking.
    const first = try languages.highlight(arena, "lua", "local x = 1");
    try testing.expectEqual(@as(usize, 0), first.len);
    try testing.expect(languages.hasLoading());

    try signaler.event.wait(testing.io);
    try testing.expect(languages.drainReady());
    try testing.expect(!languages.hasLoading());
    try testing.expectEqual(@as(?[]u8, null), languages.takeNotice());

    // Subsequent call uses the compiled grammar immediately.
    const second = try languages.highlight(arena, "lua", "local x = 1");
    try testing.expect(second.len > 0);
}

test "syntax: deinit joins in-flight async grammar loads without leaking" {
    var languages: Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    const Noop = struct {
        fn onReady(_: *anyopaque) void {}
    };
    var dummy: u8 = 0;
    languages.enableAsync(.{ .ctx = &dummy, .call = Noop.onReady });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    _ = try languages.highlight(arena_state.allocator(), "lua", "return 1");
    _ = try languages.highlight(arena_state.allocator(), "json", "{\"a\":1}");
    languages.deinit();
}

test "syntax: getOrLoad frees loaded grammar on cache insertion failure" {
    if (helpers.grammars_dir.len == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    defer Languages.get_or_load_tw.reset();
    for (std.meta.tags(Languages.get_or_load_tw.FailPoint)) |point| {
        var languages: Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
        defer languages.deinit();

        Languages.get_or_load_tw.errorAlways(point, error.OutOfMemory);
        try testing.expectError(error.OutOfMemory, languages.highlight(arena, "lua", "local x = 1"));
        try Languages.get_or_load_tw.end(.reset);
    }
}

test "syntax: openGrammarDetached closes DynLib once when failedLoad fails" {
    if (helpers.grammars_dir.len == 0) return error.SkipZigTest;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "lua");
    const src_lib = try Io.Dir.path.join(arena, &.{ helpers.grammars_dir, "lua", lib_filename });
    const dst_lib = try Io.Dir.path.join(arena, &.{ tmp.path(), "lua", lib_filename });
    try Io.Dir.cwd().copyFile(src_lib, Io.Dir.cwd(), dst_lib, io, .{});

    var languages: Languages = try .init(testing.allocator, io, &.{tmp.path()});
    defer languages.deinit();

    defer Languages.open_grammar_tw.reset();
    Languages.open_grammar_tw.errorAlways(.failed_load, error.OutOfMemory);
    try testing.expectError(error.OutOfMemory, languages.highlight(arena, "lua", "local x = 1"));
    try Languages.open_grammar_tw.end(.reset);
}
