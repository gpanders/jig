//! Writes the "what changed" site: a digest page for new commits, a digest
//! index, an Atom feed, and `feed.json` for tracking seen commits across runs.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const repo_url = "https://tangled.org/gpanders.com/jig";

pub const File = struct {
    path: []const u8,
    added: u32,
    removed: u32,
};

pub const Commit = struct {
    change: []const u8,
    commit: []const u8,
    date: []const u8,
    subject: []const u8,
    files: []const File,
};

/// Commits from one run, newest first.
pub const Digest = struct {
    id: []const u8,
    commits: []const Commit,
};

/// The digests, newest first.
pub const Feed = struct {
    digests: []const Digest = &.{},
};

pub const Module = struct {
    name: []const u8,
    commits: u32,
    added: u32,
    removed: u32,
};

const template =
    \\"{\"change\":" ++ json(change_id)
    \\++ ",\"commit\":" ++ json(commit_id)
    \\++ ",\"date\":" ++ json(author.timestamp().utc().format("%Y-%m-%dT%H:%M:%SZ"))
    \\++ ",\"subject\":" ++ json(description.first_line())
    \\++ ",\"files\":[" ++ self.diff().stat().files().map(|f|
    \\  "{\"path\":" ++ json(f.path())
    \\  ++ ",\"added\":" ++ f.lines_added()
    \\  ++ ",\"removed\":" ++ f.lines_removed() ++ "}").join(",")
    \\++ "]}\n"
;

const head =
    \\<!doctype html>
    \\<html lang="en">
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width">
    \\<style>
    \\body { font: 16px/1.5 system-ui, sans-serif; max-width: 50rem; margin: 2rem auto; padding: 0 1rem; }
    \\summary { cursor: pointer; }
    \\.seen { opacity: 0.6; }
    \\.seen::after { content: " (seen)"; }
    \\</style>
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 2) fatal("usage: review-feed SITE", .{});
    var site = Io.Dir.cwd().createDirPathOpen(io, argv[1], .{}) catch |err|
        fatal("{s}: {t}", .{ argv[1], err });
    defer site.close(io);

    const old: Feed = if (site.readFileAlloc(io, "feed.json", arena, .limited(64 << 20))) |json|
        std.json.parseFromSliceLeaky(Feed, arena, json, .{ .ignore_unknown_fields = true }) catch |err|
            fatal("feed.json: {t}", .{err})
    else |err| switch (err) {
        error.FileNotFound => .{},
        else => fatal("feed.json: {t}", .{err}),
    };
    const log = try std.process.run(arena, io, .{
        .argv = &.{
            "jj", "log",                  "--color=never", "--no-graph", "--ignore-working-copy",
            "-r", try revset(arena, old), "-T",            template,
        },
        .stdout_limit = .limited(64 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    if (!std.meta.eql(log.term, std.process.Child.Term{ .exited = 0 })) {
        if (log.stderr.len > 0) fatal("jj log ({any}): {s}", .{ log.term, log.stderr });
        fatal("jj log failed ({any})", .{log.term});
    }
    const commits = try parseCommits(arena, log.stdout);
    if (commits.len == 0) {
        std.log.info("no new commits", .{});
        return;
    }

    const digest: Digest = .{ .id = try digestId(arena, commits), .commits = commits };
    const feed: Feed = .{ .digests = try std.mem.concat(arena, Digest, &.{ &.{digest}, old.digests }) };
    var page: Io.Writer.Allocating = .init(arena);
    try writeDigest(&page.writer, arena, digest);
    var index: Io.Writer.Allocating = .init(arena);
    try writeIndex(&index.writer, arena, feed);
    var atom: Io.Writer.Allocating = .init(arena);
    try writeAtom(&atom.writer, arena, feed);
    var json: Io.Writer.Allocating = .init(arena);
    try json.writer.print("{f}\n", .{std.json.fmt(feed, .{ .whitespace = .indent_1 })});

    try site.createDirPath(io, "d");
    const page_path = try arena.print("d/{s}.html", .{digest.id});
    try site.writeFile(io, .{ .sub_path = page_path, .data = page.written() });
    try site.writeFile(io, .{ .sub_path = "index.html", .data = index.written() });
    try site.writeFile(io, .{ .sub_path = "feed.xml", .data = atom.written() });
    try site.writeFile(io, .{ .sub_path = "feed.json", .data = json.written() });
    std.log.info("{s}: {d} {s}", .{ page_path, commits.len, noun(commits.len) });
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(2);
}

/// Returns a repository path's module: the directory under `src/`,
/// else the top directory, else "root".
pub fn moduleOf(path: []const u8) []const u8 {
    const top_end = std.mem.findScalar(u8, path, '/') orelse return "root";
    const top = path[0..top_end];
    if (!std.mem.eql(u8, top, "src")) return top;
    const rest = path[top_end + 1 ..];
    const end = std.mem.findScalar(u8, rest, '/') orelse return top;
    return rest[0..end];
}

fn commitModules(arena: Allocator, commit: Commit) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (commit.files) |file| {
        const name = moduleOf(file.path);
        for (names.items) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else try names.append(arena, name);
    }

    std.mem.sort([]const u8, names.items, {}, stringLessThan);
    return names.items;
}

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Returns the modules changed by `commits`, sorted by name.
pub fn modules(arena: Allocator, commits: []const Commit) Allocator.Error![]const Module {
    var found: std.array_hash_map.String(Module) = .empty;
    for (commits) |commit| {
        for (try commitModules(arena, commit)) |name| {
            const entry = try found.getOrPut(arena, name);
            if (!entry.found_existing) entry.value_ptr.* = .{ .name = name, .commits = 0, .added = 0, .removed = 0 };
            entry.value_ptr.commits += 1;
        }

        for (commit.files) |file| {
            const module = found.getPtr(moduleOf(file.path)).?;
            module.added += file.added;
            module.removed += file.removed;
        }
    }

    const list = found.values();
    std.mem.sort(Module, list, {}, moduleLessThan);
    return list;
}

fn moduleLessThan(_: void, a: Module, b: Module) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Returns the jj revset for master commits after the feed's newest commit,
/// or recent master commits when the feed has no commits.
pub fn revset(arena: Allocator, feed: Feed) Allocator.Error![]const u8 {
    for (feed.digests) |digest| {
        if (digest.commits.len > 0) return arena.print("{s}..master", .{digest.commits[0].change});
    }
    return "ancestors(master, 30) ~ root()";
}

/// Parses one JSON commit on each line.
pub fn parseCommits(arena: Allocator, text: []const u8) ![]const Commit {
    var commits: std.ArrayList(Commit) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| try commits.append(arena, try std.json.parseFromSliceLeaky(Commit, arena, line, .{}));
    return commits.items;
}

/// Returns the newest commit's date and short change ID.
pub fn digestId(arena: Allocator, commits: []const Commit) Allocator.Error![]const u8 {
    if (commits.len == 0) return "empty";
    return arena.print("{s}-{s}", .{ datePrefix(commits[0].date), shortChange(commits[0].change) });
}

fn datePrefix(text: []const u8) []const u8 {
    return text[0..@min(text.len, 10)];
}

fn shortChange(text: []const u8) []const u8 {
    return text[0..@min(text.len, 8)];
}

fn noun(count: usize) []const u8 {
    return if (count == 1) "commit" else "commits";
}

const Escaped = struct {
    text: []const u8,

    pub fn format(escaped: Escaped, writer: *Io.Writer) Io.Writer.Error!void {
        for (escaped.text) |char| switch (char) {
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '&' => try writer.writeAll("&amp;"),
            '"' => try writer.writeAll("&quot;"),
            else => try writer.writeByte(char),
        };
    }
};

fn escape(text: []const u8) Escaped {
    return .{ .text = text };
}

const UrlPath = struct {
    text: []const u8,

    pub fn format(path: UrlPath, writer: *Io.Writer) Io.Writer.Error!void {
        for (path.text) |byte| {
            const safe = std.ascii.isAlphanumeric(byte) or switch (byte) {
                '/', '-', '.', '_', '~' => true,
                else => false,
            };
            if (safe) {
                try writer.writeByte(byte);
            } else {
                try writer.print("%{X:0>2}", .{byte});
            }
        }
    }
};

fn urlPath(text: []const u8) UrlPath {
    return .{ .text = text };
}

fn writeSummary(writer: *Io.Writer, arena: Allocator, commits: []const Commit) !void {
    const mods = try modules(arena, commits);
    try writer.print("{d} {s}", .{ commits.len, noun(commits.len) });
    if (mods.len == 0) return;
    try writer.writeAll(" in ");
    for (mods, 0..) |module, index| {
        try writer.print("{s}{f}", .{ if (index == 0) "" else ", ", escape(module.name) });
    }
}

/// Writes one digest's HTML page.
pub fn writeDigest(writer: *Io.Writer, arena: Allocator, digest: Digest) !void {
    const count = digest.commits.len;
    const date = datePrefix(digest.id);
    try writer.writeAll(head);
    try writer.print("<title>jig: {d} {s} on {f}</title>\n", .{ count, noun(count), escape(date) });
    try writer.print("<p><a href=\"../\">All changes</a></p>\n<h1>{d} {s} on {f}</h1>\n", .{
        count, noun(count), escape(date),
    });
    try writer.writeAll("<p>Show a module: <button data-module=\"\">all</button>\n");
    for (try modules(arena, digest.commits)) |module| {
        try writer.print("<button data-module=\"{f}\">{f}: {d} {s}, +{d} -{d}</button>\n", .{
            escape(module.name), escape(module.name),
            module.commits,      noun(module.commits),
            module.added,        module.removed,
        });
    }

    try writer.writeAll("</p>\n<ol>\n");
    for (digest.commits) |commit| {
        try writer.writeAll("<li class=\"commit\" data-modules=\" ");
        for (try commitModules(arena, commit)) |name| try writer.print("{f} ", .{escape(name)});
        try writer.print("\"><details><summary><a href=\"{s}/commit/{f}\">{f}</a> {f}</summary>\n<ul>\n", .{
            repo_url, urlPath(commit.commit), escape(commit.subject), escape(datePrefix(commit.date)),
        });
        for (commit.files) |file| {
            try writer.print("<li><a href=\"{s}/blob/{f}/{f}\">{f}</a> +{d} -{d}</li>\n", .{
                repo_url, urlPath(commit.commit), urlPath(file.path), escape(file.path), file.added, file.removed,
            });
        }

        try writer.writeAll("</ul>\n</details></li>\n");
    }

    try writer.print("</ol>\n<script data-id=\"{f}\">\n", .{escape(digest.id)});
    try writer.writeAll(
        \\localStorage.setItem("seen:" + document.currentScript.dataset.id, "1")
        \\for (const button of document.querySelectorAll("button[data-module]")) {
        \\  button.onclick = () => {
        \\    const name = button.dataset.module
        \\    for (const commit of document.querySelectorAll(".commit")) {
        \\      commit.hidden = name !== "" && !commit.dataset.modules.includes(` ${name} `)
        \\    }
        \\  }
        \\}
        \\</script>
        \\
    );
}

/// Writes the digest index HTML page.
pub fn writeIndex(writer: *Io.Writer, arena: Allocator, feed: Feed) !void {
    try writer.writeAll(head);
    try writer.writeAll(
        \\<title>What changed in jig</title>
        \\<h1>What changed in jig</h1>
        \\<p>Each digest holds the new commits on master since the one before. <a href="feed.xml">Atom feed</a></p>
        \\<ul>
        \\
    );
    for (feed.digests) |digest| {
        try writer.print("<li data-id=\"{f}\"><a href=\"d/{f}.html\">{f}</a>: ", .{
            escape(digest.id), urlPath(digest.id), escape(datePrefix(digest.id)),
        });
        try writeSummary(writer, arena, digest.commits);
        try writer.writeAll("</li>\n");
    }

    try writer.writeAll(
        \\</ul>
        \\<script>
        \\for (const item of document.querySelectorAll("li[data-id]")) {
        \\  if (localStorage.getItem("seen:" + item.dataset.id)) item.classList.add("seen")
        \\}
        \\</script>
        \\
    );
}

/// Writes the digests as an Atom feed.
pub fn writeAtom(writer: *Io.Writer, arena: Allocator, feed: Feed) !void {
    const latest_date: []const u8 = for (feed.digests) |digest| {
        if (digest.commits.len > 0) break digest.commits[0].date;
    } else "";
    try writer.print(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<feed xmlns="http://www.w3.org/2005/Atom">
        \\<title>What changed in jig</title>
        \\<id>{s}</id>
        \\<updated>{f}</updated>
        \\<author><name>jig</name></author>
        \\<link href="index.html"/>
        \\
    , .{ repo_url, escape(latest_date) });
    for (feed.digests) |digest| {
        const entry_date = if (digest.commits.len > 0) digest.commits[0].date else "";
        try writer.writeAll("<entry>\n<title>");
        try writeSummary(writer, arena, digest.commits);
        try writer.print(
            \\</title>
            \\<id>{s}#{f}</id>
            \\<updated>{f}</updated>
            \\<link href="d/{f}.html"/>
            \\<summary>
        , .{ repo_url, escape(digest.id), escape(entry_date), urlPath(digest.id) });
        for (digest.commits, 0..) |commit, index| {
            try writer.print("{s}{f}", .{ if (index == 0) "" else "\n", escape(commit.subject) });
        }

        try writer.writeAll("</summary>\n</entry>\n");
    }

    try writer.writeAll("</feed>\n");
}

const testing = std.testing;

const test_digest: Digest = .{ .id = "2026-12-08-tkmsvmkp", .commits = &.{
    .{
        .change = "tkmsvmkpqzlt",
        .commit = "eab7721d",
        .date = "2026-12-08T00:24:20Z",
        .subject = "Report <slow> frames",
        .files = &.{
            .{ .path = "AGENTS.md", .added = 1, .removed = 1 },
            .{ .path = "src/tui/App.zig", .added = 41, .removed = 5 },
        },
    },
    .{
        .change = "ypoosmnllnvp",
        .commit = "cf01b10c",
        .date = "2026-12-08T00:19:17Z",
        .subject = "Write facts & links",
        .files = &.{
            .{ .path = "lint/review.zig", .added = 185, .removed = 0 },
            .{ .path = "src/tui/Editor.zig", .added = 3, .removed = 2 },
        },
    },
} };

test "a module is the directory under src, else the top directory, else root" {
    try testing.expectEqualStrings("tui", moduleOf("src/tui/App.zig"));
    try testing.expectEqualStrings("src", moduleOf("src/main.zig"));
    try testing.expectEqualStrings("lint", moduleOf("lint/feed.zig"));
    try testing.expectEqualStrings("root", moduleOf("AGENTS.md"));
}

test "modules count the commits and lines that change each module" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualDeep(&[_]Module{
        .{ .name = "lint", .commits = 1, .added = 185, .removed = 0 },
        .{ .name = "root", .commits = 1, .added = 1, .removed = 1 },
        .{ .name = "tui", .commits = 2, .added = 44, .removed = 7 },
    }, try modules(arena.allocator(), test_digest.commits));
}

test "the revset starts after the newest commit of the feed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("ancestors(master, 30) ~ root()", try revset(arena.allocator(), .{}));
    try testing.expectEqualStrings(
        "tkmsvmkpqzlt..master",
        try revset(arena.allocator(), .{ .digests = &.{test_digest} }),
    );
}

test "commits parse from JSON lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const first = "{\"change\":\"tkmsvmkpqzlt\",\"commit\":\"eab7721d\",\"date\":\"2026-12-08T00:24:20Z\"," ++
        "\"subject\":\"Report <slow> frames\",\"files\":[{\"path\":\"AGENTS.md\",\"added\":1,\"removed\":1}," ++
        "{\"path\":\"src/tui/App.zig\",\"added\":41,\"removed\":5}]}";
    const second = "{\"change\":\"ypoosmnllnvp\",\"commit\":\"cf01b10c\",\"date\":\"2026-12-08T00:19:17Z\"," ++
        "\"subject\":\"Write facts & links\",\"files\":[{\"path\":\"lint/review.zig\",\"added\":185,\"removed\":0}," ++
        "{\"path\":\"src/tui/Editor.zig\",\"added\":3,\"removed\":2}]}";
    const commits = try parseCommits(arena.allocator(), first ++ "\n" ++ second ++ "\n");
    try testing.expectEqualDeep(test_digest.commits, commits);
}

test "a digest ID is the date and short change ID of the newest commit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(test_digest.id, try digestId(arena.allocator(), test_digest.commits));
}

test "a digest page links each commit and file and escapes the text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    try writeDigest(&out.writer, arena.allocator(), test_digest);
    const page = out.written();
    const expected = [_][]const u8{
        "<title>jig: 2 commits on 2026-12-08</title>",
        "<button data-module=\"tui\">tui: 2 commits, +44 -7</button>",
        "<li class=\"commit\" data-modules=\" root tui \">",
        "<a href=\"" ++ repo_url ++ "/commit/eab7721d\">Report &lt;slow&gt; frames</a>",
        "<a href=\"" ++ repo_url ++ "/blob/cf01b10c/lint/review.zig\">lint/review.zig</a> +185 -0",
        "Write facts &amp; links",
        "<script data-id=\"2026-12-08-tkmsvmkp\">",
        "localStorage.setItem(\"seen:\" + document.currentScript.dataset.id, \"1\")",
    };
    for (expected) |text| {
        if (std.mem.find(u8, page, text) == null) {
            std.debug.print("missing: {s}\n", .{text});
            return error.TestUnexpectedResult;
        }
    }
}

test "the index lists each digest with its commits and modules" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    try writeIndex(&out.writer, arena.allocator(), .{ .digests = &.{test_digest} });
    const index = out.written();
    const item = "<li data-id=\"2026-12-08-tkmsvmkp\"><a href=\"d/2026-12-08-tkmsvmkp.html\">2026-12-08</a>: " ++
        "2 commits in lint, root, tui</li>";
    try testing.expect(std.mem.find(u8, index, item) != null);
    try testing.expect(std.mem.find(u8, index, "<a href=\"feed.xml\">") != null);
}

test "the Atom feed has an entry for each digest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    try writeAtom(&out.writer, arena.allocator(), .{ .digests = &.{test_digest} });
    try testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<feed xmlns="http://www.w3.org/2005/Atom">
        \\<title>What changed in jig</title>
        \\<id>https://tangled.org/gpanders.com/jig</id>
        \\<updated>2026-12-08T00:24:20Z</updated>
        \\<author><name>jig</name></author>
        \\<link href="index.html"/>
        \\<entry>
        \\<title>2 commits in lint, root, tui</title>
        \\<id>https://tangled.org/gpanders.com/jig#2026-12-08-tkmsvmkp</id>
        \\<updated>2026-12-08T00:24:20Z</updated>
        \\<link href="d/2026-12-08-tkmsvmkp.html"/>
        \\<summary>Report &lt;slow&gt; frames
        \\Write facts &amp; links</summary>
        \\</entry>
        \\</feed>
        \\
    , out.written());
}

test "digest rendering escapes special characters, encodes URL paths, and handles empty commits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const special: Digest = .{
        .id = "bad\"</script>",
        .commits = &.{.{
            .change = "abc",
            .commit = "123",
            .date = "2026",
            .subject = "empty",
            .files = &.{.{ .path = "docs/a #1?x%20.md", .added = 1, .removed = 0 }},
        }},
    };
    var page: Io.Writer.Allocating = .init(arena.allocator());
    try writeDigest(&page.writer, arena.allocator(), special);
    try testing.expect(std.mem.find(u8, page.written(), "<script data-id=\"bad&quot;&lt;/script&gt;\">") != null);
    try testing.expect(std.mem.find(u8, page.written(), "/blob/123/docs/a%20%231%3Fx%2520.md\">") != null);

    const no_files: Digest = .{
        .id = "2026-12-08-empty",
        .commits = &.{.{
            .change = "abcdefgh",
            .commit = "1234",
            .date = "2026-12-08T00:00:00Z",
            .subject = "Empty commit",
            .files = &.{},
        }},
    };
    var idx: Io.Writer.Allocating = .init(arena.allocator());
    try writeIndex(&idx.writer, arena.allocator(), .{ .digests = &.{no_files} });
    try testing.expect(std.mem.find(u8, idx.written(), "1 commit</li>") != null);

    var empty_atom: Io.Writer.Allocating = .init(arena.allocator());
    try writeAtom(&empty_atom.writer, arena.allocator(), .{});
    try testing.expect(std.mem.find(u8, empty_atom.written(), "<updated></updated>") != null);
}
