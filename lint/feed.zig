//! Writes the "what changed" site: a page for each digest of new commits,
//! an index of the digests, an Atom feed and `feed.json`, which the next
//! run reads to find the commits that are new.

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

/// The commits of one run, newest first.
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
    \\  "{\"path\":" ++ json(f.path().display())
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
        .argv = &.{ "jj", "log", "--no-graph", "--ignore-working-copy", "-r", try revset(arena, old), "-T", template },
    });
    if (!std.meta.eql(log.term, std.process.Child.Term{ .exited = 0 })) fatal("jj log: {s}", .{log.stderr});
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

/// Returns the module of a repository path: the directory under `src/`,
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

/// Returns the modules the commits change, sorted by name.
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

/// Returns the jj revset of the commits on master after the feed's newest
/// commit, or of the latest commits on master when the feed is empty.
pub fn revset(arena: Allocator, feed: Feed) Allocator.Error![]const u8 {
    if (feed.digests.len == 0) return "ancestors(master, 30) ~ root()";
    return arena.print("{s}..master", .{feed.digests[0].commits[0].change});
}

/// Parses one JSON commit on each line.
pub fn parseCommits(arena: Allocator, text: []const u8) ![]const Commit {
    var commits: std.ArrayList(Commit) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| try commits.append(arena, try std.json.parseFromSliceLeaky(Commit, arena, line, .{}));
    return commits.items;
}

/// Returns the date and the short change ID of the newest commit.
pub fn digestId(arena: Allocator, commits: []const Commit) Allocator.Error![]const u8 {
    return arena.print("{s}-{s}", .{ commits[0].date[0..10], commits[0].change[0..8] });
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

fn writeSummary(writer: *Io.Writer, arena: Allocator, commits: []const Commit) !void {
    try writer.print("{d} {s} in ", .{ commits.len, noun(commits.len) });
    for (try modules(arena, commits), 0..) |module, index| {
        try writer.print("{s}{f}", .{ if (index == 0) "" else ", ", escape(module.name) });
    }
}

/// Writes the HTML page of one digest.
pub fn writeDigest(writer: *Io.Writer, arena: Allocator, digest: Digest) !void {
    const count = digest.commits.len;
    const date = digest.id[0..10];
    try writer.writeAll(head);
    try writer.print("<title>jig: {d} {s} on {s}</title>\n", .{ count, noun(count), date });
    try writer.print("<p><a href=\"../\">All changes</a></p>\n<h1>{d} {s} on {s}</h1>\n", .{
        count, noun(count), date,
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
        try writer.print("\"><details><summary><a href=\"{s}/commit/{s}\">{f}</a> {s}</summary>\n<ul>\n", .{
            repo_url, commit.commit, escape(commit.subject), commit.date[0..10],
        });
        for (commit.files) |file| {
            try writer.print("<li><a href=\"{s}/blob/{s}/{f}\">{f}</a> +{d} -{d}</li>\n", .{
                repo_url, commit.commit, escape(file.path), escape(file.path), file.added, file.removed,
            });
        }

        try writer.writeAll("</ul>\n</details></li>\n");
    }

    try writer.writeAll("</ol>\n<script>\n");
    try writer.print("localStorage.setItem(\"seen:{s}\", \"1\")\n", .{digest.id});
    try writer.writeAll(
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

/// Writes the HTML index of the digests.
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
        try writer.print("<li data-id=\"{s}\"><a href=\"d/{s}.html\">{s}</a>: ", .{
            digest.id, digest.id, digest.id[0..10],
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
    try writer.print(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<feed xmlns="http://www.w3.org/2005/Atom">
        \\<title>What changed in jig</title>
        \\<id>{s}</id>
        \\<updated>{s}</updated>
        \\<author><name>jig</name></author>
        \\<link href="index.html"/>
        \\
    , .{ repo_url, feed.digests[0].commits[0].date });
    for (feed.digests) |digest| {
        try writer.writeAll("<entry>\n<title>");
        try writeSummary(writer, arena, digest.commits);
        try writer.print(
            \\</title>
            \\<id>{s}#{s}</id>
            \\<updated>{s}</updated>
            \\<link href="d/{s}.html"/>
            \\<summary>
        , .{ repo_url, digest.id, digest.commits[0].date, digest.id });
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
        "localStorage.setItem(\"seen:2026-12-08-tkmsvmkp\", \"1\")",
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
