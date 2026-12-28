//! Counts of the detours an agent took through the installed documentation.

const std = @import("std");

const Session = @import("../Session.zig");
const Str = Session.Str;

const Friction = @This();

test "friction counts repeated pages, searches, errors, and binary inspection" {
    const calls = [_]Session.Call{
        read("/i/share/jig/doc/protocol.md"),
        read("/i/share/jig/doc/protocol.md"),
        read("/work/client.py"),
        bash("grep -n stream_discarded doc/protocol.md", 0),
        bash("grep -rn 'params.calls' doc types", 1),
        bash("grep -n main client.py", 1),
        bash("python3 client.py", 2),
        bash("strings /i/bin/jig | grep reply", 0),
        bash("jig --help", 0),
    };
    const friction = count(&.{ .calls = &calls });
    try std.testing.expectEqual(1, friction.repeated_reads);
    try std.testing.expectEqual(2, friction.searches);
    try std.testing.expectEqual(1, friction.empty_searches);
    try std.testing.expectEqual(1, friction.errors);
    try std.testing.expectEqual(1, friction.inspections);
}

test "pages that shell commands print count as reads" {
    const calls = [_]Session.Call{
        bash("cd /i/share/jig/doc; cat tools-and-hooks.md; cat configuration.md", 0),
        bash("cd /i/share/jig/doc; wc -l tools-and-hooks.md; sed -n '1,220p' tools-and-hooks.md", 0),
        read("/i/share/jig/doc/configuration.md"),
        bash("cat > notes.md <<'EOF'\ncat doc/protocol.md\nEOF", 0),
        bash("cat notes.md > copy.txt", 0),
        bash("cat /i/share/jig/doc/protocol.md 2>/dev/null | head -50", 0),
    };
    try std.testing.expectEqual(2, count(&.{ .calls = &calls }).repeated_reads);
}

test "searches of the documentation directory count, and searches of other output do not" {
    const calls = [_]Session.Call{
        bash("grep -Rni \"fake\" /i/share/jig/doc | head -50", 0),
        bash("cd /i/share/jig/doc; grep -rn \"fake\" . | head -30; jig session --help", 0),
        bash("cat /i/share/jig/doc/index.md; env | grep HOME", 0),
        bash("ls /i/share/jig/types && grep -n turn_end /i/share/jig/types/jig.lua", 0),
    };
    try std.testing.expectEqual(3, count(&.{ .calls = &calls }).searches);
}

repeated_reads: u32 = 0,
searches: u32 = 0,
empty_searches: u32 = 0,
errors: u32 = 0,
inspections: u32 = 0,

pub fn count(session: *const Session) Friction {
    var friction: Friction = .{};
    for (session.calls, 0..) |call, i| {
        var pages: Pages = .init(call);
        while (pages.next()) |page| {
            if (wasRead(session.calls[0..i], page)) friction.repeated_reads += 1;
        }
        const command = if (call.is("bash")) call.input.command else "";
        const search = isSearch(command);
        const empty = search and call.facts.code == 1;
        if (search) friction.searches += 1;
        if (empty) friction.empty_searches += 1;
        if (inspects(command)) friction.inspections += 1;
        const exit_failed = if (call.facts.code) |code| code != 0 else false;
        const grep_miss = call.facts.code == 1 and containsAny(command, &.{"grep"});
        if ((call.failed == true or exit_failed) and !grep_miss) friction.errors += 1;
    }
    return friction;
}

fn wasRead(calls: []const Session.Call, page: Str) bool {
    for (calls) |call| {
        var pages: Pages = .init(call);
        while (pages.next()) |earlier| if (std.mem.eql(u8, earlier, page)) return true;
    }
    return false;
}

/// The names of the documentation pages that a call prints.
const Pages = struct {
    path: ?Str = null,
    steps: Steps = .init(""),
    words: std.mem.TokenIterator(u8, .any) = std.mem.tokenizeAny(u8, "", " "),

    fn init(call: Session.Call) Pages {
        if (call.is("read")) return .{ .path = call.input.path };
        return .{ .steps = .init(if (call.is("bash")) call.input.command else "") };
    }

    fn next(self: *Pages) ?Str {
        if (self.path) |path| {
            self.path = null;
            return if (isDocs(path)) std.Io.Dir.path.basename(path) else null;
        }
        while (true) {
            while (self.words.next()) |word| {
                const page = std.mem.trim(u8, word, "'\"");
                const is_page = isDocs(page) or (self.steps.in_docs and !std.mem.startsWith(u8, page, "-"));
                if (is_page and std.Io.Dir.path.extension(page).len > 0) return std.Io.Dir.path.basename(page);
            }
            const step = self.steps.next() orelse return null;
            const printed = std.mem.sliceTo(step, '|');
            self.words = std.mem.tokenizeAny(u8, printed, " \t");
            const program = self.words.next() orelse continue;
            const prints = for ([_]Str{ "cat", "sed", "head", "tail", "less", "nl", "awk" }) |name| {
                if (std.mem.eql(u8, program, name)) break true;
            } else false;
            if (!prints) self.words = std.mem.tokenizeAny(u8, "", " ");
        }
    }
};

/// The commands of a shell script up to its first here-document. A pipeline is one command.
const Steps = struct {
    parts: std.mem.TokenIterator(u8, .any),
    in_docs: bool = false,

    fn init(command: Str) Steps {
        const end = std.mem.find(u8, command, "<<") orelse command.len;
        return .{ .parts = std.mem.tokenizeAny(u8, command[0..end], ";&\n") };
    }

    fn next(self: *Steps) ?Str {
        while (self.parts.next()) |part| {
            const step = std.mem.trim(u8, part, " \t");
            if (!std.mem.startsWith(u8, step, "cd ")) return step;
            self.in_docs = isDocs(step);
        }
        return null;
    }
};

fn isSearch(command: Str) bool {
    var steps: Steps = .init(command);
    while (steps.next()) |step| {
        if ((steps.in_docs or isDocs(step)) and containsAny(step, &.{ "grep ", "rg " })) return true;
    }
    return false;
}

fn isDocs(text: Str) bool {
    return containsAny(text, &.{ "doc/", "types/", "/doc", "/types", " doc", " types" });
}

fn inspects(command: Str) bool {
    return containsAny(command, &.{ "strings ", "otool ", "nm ", "xxd ", "hexdump " }) and
        containsAny(command, &.{ "bin/jig", "which jig" });
}

fn containsAny(text: Str, needles: []const Str) bool {
    for (needles) |needle| if (std.mem.find(u8, text, needle) != null) return true;
    return false;
}

fn read(path: Str) Session.Call {
    return .{ .id = "", .name = "read", .step = 0, .input = .{ .path = path }, .failed = false };
}

fn bash(command: Str, code: i32) Session.Call {
    return .{
        .id = "",
        .name = "bash",
        .step = 0,
        .input = .{ .command = command },
        .failed = false,
        .facts = .{ .recorded = true, .code = code },
    };
}
