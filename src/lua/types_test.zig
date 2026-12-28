//! Checks that `jig.lua` declares the same API as the runtime `jig` table.

const std = @import("std");
const testing = std.testing;

const extension = @import("extension.zig");
const TestHost = extension.TestHost;

/// The part of the API that only scripts of the `lua` tool have.
const script_only = "jig.async";

/// Fails and lists each difference between `declared` and the `jig` table.
const compare =
    \\local wrong, seen = {}, {}
    \\local containers = { ["function"] = "function", table = "table" }
    \\for name, kind in pairs(declared) do
    \\  local value = _G
    \\  for part in name:gmatch("[^.]+") do value = value ~= nil and value[part] or nil end
    \\  if value == nil and kind ~= "nil" then
    \\    wrong[#wrong + 1] = name .. " is declared but does not exist"
    \\  elseif kind ~= "nil" and kind ~= (containers[type(value)] or "value") then
    \\    wrong[#wrong + 1] = name .. " is declared as a " .. kind .. " but is a " .. type(value)
    \\  end
    \\end
    \\local function walk(table, prefix)
    \\  if seen[table] then return end
    \\  seen[table] = true
    \\  for key, value in next, table do
    \\    local name = prefix .. "." .. tostring(key)
    \\    if type(value) == "function" then
    \\      if not declared[name] then wrong[#wrong + 1] = name .. " is not declared" end
    \\      if not tostring(key):find("^%l[%l%d]*$") then
    \\        wrong[#wrong + 1] = name .. " is not lowercase without underscores"
    \\      end
    \\    elseif type(value) == "table" then
    \\      if prefix == "jig" and not declared[name] then wrong[#wrong + 1] = name .. " is not declared" end
    \\      walk(value, name)
    \\    end
    \\  end
    \\end
    \\walk(jig, "jig")
    \\table.sort(wrong)
    \\if #wrong > 0 then error(table.concat(wrong, ", "), 0) end
;

test "jig.lua declares every function and table of the runtime API" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    var source: std.Io.Writer.Allocating = .init(testing.allocator);
    defer source.deinit();
    const out = &source.writer;
    try out.writeAll("local declared = {\n");
    var lines = std.mem.splitScalar(u8, extension.types, '\n');
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, line, "function jig.")) |rest| {
            const name, _ = std.mem.cutScalar(u8, rest, '(') orelse return error.TestUnexpectedResult;
            if (std.mem.startsWith(u8, name, script_only["jig.".len..] ++ ".")) continue;
            try out.print("[\"jig.{s}\"] = \"function\",\n", .{name});
        } else if (std.mem.startsWith(u8, line, "jig.")) {
            const name, const value = std.mem.cut(u8, line, " = ") orelse return error.TestUnexpectedResult;
            if (std.mem.eql(u8, name, script_only)) continue;
            const kind = if (std.mem.eql(u8, value, "nil")) "nil" else if (value[0] == '{') "table" else "value";
            try out.print("[\"{s}\"] = \"{s}\",\n", .{ name, kind });
        }
    }
    try out.writeAll("}\n");
    try out.writeAll(compare);
    try t.load(source.written());
    try testing.expectEqualStrings("", t.lastNotice());
}

fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '.';
}

test "every type that jig.lua uses is declared once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var wrong: std.ArrayList(u8) = .empty;
    var declared: std.StringHashMapUnmanaged(void) = .empty;

    var declarations = std.mem.splitScalar(u8, extension.types, '\n');
    while (declarations.next()) |line| {
        const rest = std.mem.cutPrefix(u8, line, "---@class ") orelse
            std.mem.cutPrefix(u8, line, "---@alias ") orelse continue;
        const name = nameAt(rest, 0);
        const entry = try declared.getOrPut(arena, name);
        if (entry.found_existing) try wrong.print(arena, "{s} is declared twice\n", .{name});
    }

    var lines = std.mem.splitScalar(u8, extension.types, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "---@")) continue;
        var at: usize = 0;
        while (std.mem.findPos(u8, line, at, "jig.")) |found| {
            const name = nameAt(line, found);
            at = found + name.len;
            if (found > 0 and (line[found - 1] == '`' or isNameByte(line[found - 1]))) continue;
            if (!std.ascii.isUpper(name[(std.mem.findScalarLast(u8, name, '.') orelse continue) + 1 ..][0])) continue;
            if (!declared.contains(name)) try wrong.print(arena, "{s} is not declared\n", .{name});
        }
    }
    try testing.expectEqualStrings("", wrong.items);
}

/// The dotted name that starts at `start` of `text`, without a final dot.
fn nameAt(text: []const u8, start: usize) []const u8 {
    var end = start;
    while (end < text.len and isNameByte(text[end])) end += 1;
    return std.mem.trimEnd(u8, text[start..end], ".");
}
