//! Runs a short Lua script in a fresh sandboxed VM per call.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const owned = @import("../base/owned.zig");
const lua_content = @import("../lua/content.zig");
const library = @import("../lua/library.zig");
const lua = @import("../lua/lua.zig");
const lua_result = @import("../lua/result.zig");
const lua_store = @import("../lua/store.zig");
const lua_ui = @import("../lua/ui.zig");
const agents = @import("../prompt/agents.zig");
const content = @import("../protocol/content.zig");
const dialogs = @import("../protocol/dialog.zig");
const protocol = @import("../protocol/protocol.zig");
const ui_status = @import("../protocol/status.zig");
const models = @import("../providers/models.zig");
const provider = @import("../providers/provider.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const Journal = @import("../session/Journal.zig");
const Store = @import("../session/Store.zig");
const mcp = @import("mcp.zig");
const registry_mod = @import("registry.zig");
const schema = @import("schema.zig");
const staged = @import("staged.zig");
const tools = @import("tools.zig");
const watched_calls = @import("watched.zig");
const JsonCall = watched_calls.JsonCall;
const StagedCall = watched_calls.StagedCall;

pub const default_memory_limit: usize = 64 * 1024 * 1024;
pub const default_hook_instructions: c_int = 1_000;
pub const default_timeout: f64 = 300;
pub const default_max_calls: u32 = 200;
pub const default_max_model_calls: u32 = 50;
pub const default_store_bytes: usize = 8 * 1024 * 1024;
const max_nesting: u8 = 4;
const max_concurrent_calls: usize = 16;
const max_pattern_bytes: usize = 1024;
const max_pattern_repeats: usize = 16;
const max_pattern_optionals: usize = 8;
const max_pattern_wildcards: usize = 4;

/// Read-only snapshot of one live agent in the session tree.
pub const AgentSummary = struct {
    id: []const u8,
    parent: ?[]const u8 = null,
    name: []const u8 = "",
    title: []const u8 = "",
    state: []const u8 = "quiescent",
    model: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
    cwd: []const u8 = "",
    running_jobs: u32 = 0,
};

/// Read-only metadata for one configured agent definition.
pub const AgentDefInfo = struct {
    name: []const u8,
    description: []const u8 = "",
    model: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
    tools: ?[]const []const u8 = null,
};

pub const HistoryError = error{ OutOfMemory, ReadFailed, Canceled };

pub const Post = library.Post;

/// Resource limits for one `lua` script execution.
pub const Limits = struct {
    /// Memory cap for the throwaway Lua VM, in bytes.
    memory: usize = default_memory_limit,
    /// Maximum output bytes captured from `print` and return values.
    output_bytes: usize = tools.max_output_bytes,
    /// Maximum output lines captured from `print` and return values.
    output_lines: usize = tools.max_output_lines,
    /// Maximum nested tool calls allowed per script.
    calls: u32 = default_max_calls,
    /// Maximum `jig.models.*` calls allowed per script.
    model_calls: u32 = default_max_model_calls,
    /// Maximum total bytes kept in the session `jig.store`.
    store_bytes: usize = default_store_bytes,
};

fn timeoutMs(seconds: f64) ?i64 {
    if (!std.math.isFinite(seconds) or seconds <= 0) return null;
    const ms = seconds * @as(f64, @floatFromInt(std.time.ms_per_s));
    const cap: f64 = @floatFromInt(std.math.maxInt(i64) / 2);
    if (ms >= cap) return std.math.maxInt(i64) / 2;
    return @max(@as(i64, 1), @as(i64, @intFromFloat(ms)));
}

pub const definition = .{
    .name = "lua",
    .icon = "code",
    .description = "Run a Lua script in a fresh sandboxed VM. Print what you want returned.",
    .prompt = &.{
        "Combine tool calls in Lua. Run concurrent work with jig.async. Return only the results you need.",
        "For long workflows use background=true and timeout=0.",
        "Use jig.time.sleep(seconds) for interruptible waits without spending tool calls.",
        "Save checkpoints and helper source in jig.store. Reload with load(jig.store.get(key), \"=\" .. key, \"t\")().",
        "Use jig.models.text for stateless classification, summarization or extraction.",
    },
    .visibility = .direct,
    .Args = Args,
    .execute = execute,
};

pub const Args = struct {
    script: schema.String(.{ .description = "Lua script to run.", .min_length = 1 }),
    timeout: ?schema.Number(.{
        .description = "Seconds before the script is stopped. Default: 300. Pass 0 for no limit.",
        .min = 0,
    }) = null,
};

pub const Output = struct {
    text: []const u8,
    /// The part of `text` that was not shown while the script ran. Null when
    /// nothing shows output.
    rest: ?[]const u8 = null,
    /// Error text without preceding script output.
    problem: ?[]const u8 = null,
    is_error: bool = false,
    /// The images that the script printed or returned.
    images: []const tools.Image = &.{},
};

pub const Data = struct {};

pub fn resultData(_: Allocator, _: Output) Allocator.Error!Data {
    return .{};
}

pub fn renderCall(arena: Allocator, _: tools.RenderContext, args: Args) Allocator.Error!tools.RenderedCall {
    const first = firstLine(args.script.value);
    const body = try arena.alloc(content.Part, 1);
    body[0] = try content.textPart(arena, "text/x-lua", args.script.value);
    return .{
        .summary = try content.text(arena, first),
        .body = body,
    };
}

pub fn renderResult(arena: Allocator, text: []const u8, _: Data) Allocator.Error!tools.RenderedResult {
    return .{
        .body = try content.plainBody(arena, text),
    };
}

/// Lists Lua signatures and summaries for collapsed namespaces.
pub fn describe(arena: Allocator, offered: tools.Set, limits: Limits) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const mem_text = try tools.sizeText(arena, limits.memory);
    const out_text = try tools.sizeText(arena, limits.output_bytes);
    const store_text = try tools.sizeText(arena, limits.store_bytes);

    try out.print(
        arena,
        "Lua 5.5 sandbox. Streams print and keeps non-nil returns. " ++
            "string, table, math, utf8, coroutine, print, text-only load, jig. No io, os, require or debug.\n" ++
            "local result, err = jig.tools.<name>(args, callback?). " ++
            "callback(value) receives text or events until it returns non-nil. " ++
            "background = true returns {{job=id}}. background = false waits. " ++
            "Omit the flag for {{job=id,result=initial}} when a stage returns a result and state. " ++
            "Print or return an image to see it. " ++
            "Jobs outlive scripts. `jig.async` cancels tasks on exit (16 concurrent tools, sleeps or model calls). " ++
            "`jig.post` defaults to self without interrupting; `/N` is shorthand for " ++
            "`<session>/N` (`/0` for root).\n" ++
            "Built-ins: `jig.json` (encode, decode, array, null), `jig.content` (image, items), " ++
            "`jig.time` (now, monotonic, sleep, date), `jig.crypto` (randomuuid, randombytes, sha256), " ++
            "`jig.platform` (os, arch), " ++
            "`jig.store` (get, set, delete, keys, clear; JSON values), " ++
            "`jig.ui.surfaces` (set, get, list), `jig.ui.dialog`, `jig.models.list()`.\n" ++
            "`jig.agent`, `jig.agents.list()`, `jig.agents.definitions()`, `jig.jobs` (list, get), " ++
            "`jig.history(opts?)`, `jig.usage(opts?)`, `jig.limits`.\n" ++
            "Limits: {s} mem, {d} tool calls, {d} model calls, {s} store, {s} / {d} lines output.\n\n" ++
            "```lua\n" ++
            "function jig.progress(text) end\n" ++
            "---@param opts {{ to?: string|string[], name?: string, text?: string, data?: any, " ++
            "visibility?: 'both'|'user'|'agent', delivery?: 'interrupt'|'queue'|'defer' }}\n" ++
            "---@return boolean?, string?\n" ++
            "function jig.post(opts) end\n" ++
            "---@alias jig.Task {{ wait: (fun(self): boolean, ...), cancel: fun(self), done: fun(self): boolean }}\n" ++
            "---@param fn fun(): ...\n" ++
            "---@return jig.Task\n" ++
            "function jig.async.start(fn) end\n" ++
            "---@param ... jig.Task\n" ++
            "---@return jig.Task\n" ++
            "function jig.async.waitany(...) end\n" ++
            "---@param ... fun(): any\n" ++
            "---@return table results, table errors\n" ++
            "function jig.async.all(...) end\n" ++
            "---@param ... fun(): ...\n" ++
            "---@return integer winner, boolean ok, ...\n" ++
            "function jig.async.race(...) end\n" ++
            "---@param s number\n" ++
            "---@param fn fun(): ...\n" ++
            "---@return boolean ok, ...\n" ++
            "function jig.async.timeout(s, fn) end\n" ++
            "---@param req {{ model: string, system?: string, prompt?: string, messages?: table[], " ++
            "thinking?: string, max_output?: integer, timeout?: number, schema?: table }}\n" ++
            "---@return {{ text: string, data?: table, thinking?: string, finish: string, model: string, " ++
            "usage: table }}? " ++
            "reply, string? err\n" ++
            "function jig.models.text(req) end\n" ++
            "---@param req {{ data: string, media_type: string, model: string, language?: string, " ++
            "terms?: string[], prompt?: string, timeout?: number }}\n" ++
            "---@return {{ text: string, model: string }}? reply, string? err\n" ++
            "function jig.models.transcribe(req) end\n" ++
            "---@param req {{ model: string, input: string|table, questions: table<string, {{ prompt: string, " ++
            "options?: table|string[], levels?: string[] }}>, timeout?: number }}\n" ++
            "---@return {{ answers: table<string, {{ probability?: number, choice?: string, score?: number }}> }}? " ++
            "reply, string? err\n" ++
            "function jig.models.classify(req) end\n" ++
            "---@alias jig.Style {{ role?: 'normal'|'muted'|'accent'|'added'|'removed'|'warning'|'error'|'hint', " ++
            "bold?: boolean, italic?: boolean, prefix?: boolean }}\n" ++
            "---@alias jig.Span string|{{ [1]: string, [2]?: jig.Style }}\n" ++
            "---@alias jig.Segment jig.Span|jig.Span[]\n" ++
            "---@alias jig.Part {{ title?: string, id?: string, fold?: 'collapsed'|'expanded', " ++
            "layout?: 'stack'|'tabs', parts?: jig.Part[], " ++
            "file?: {{ path: string, start?: integer, highlights?: table[] }}, " ++
            "actions?: {{ name: string, label?: string, icon?: string, args?: table }}[], " ++
            "bundle?: table<string, any> }}\n" ++
            "---@alias jig.Body string|jig.Segment|jig.Part[]\n" ++
            "---@alias jig.SurfaceSpec {{ title?: string, body: jig.Body, data?: any, actions?: string[] }}\n" ++
            "---@alias jig.SurfaceView {{ ui: string, cols?: integer, rows?: integer, " ++
            "width?: integer, height?: integer }}\n" ++
            "---@alias jig.Surface {{ id: string, agent: string, title: string, body: jig.Part[], " ++
            "data?: any, actions: string[], version: integer, views: jig.SurfaceView[] }}\n" ++
            "---@param id string\n" ++
            "---@param surface jig.SurfaceSpec?\n" ++
            "---@param opts? {{ persist?: boolean, open?: boolean }}\n" ++
            "function jig.ui.surfaces.set(id, surface, opts) end\n" ++
            "---@param id string\n" ++
            "---@return jig.Surface?\n" ++
            "function jig.ui.surfaces.get(id) end\n" ++
            "---@return jig.Surface[]\n" ++
            "function jig.ui.surfaces.list() end\n" ++
            "---@alias jig.Option string|{{ label: string, description?: string, value?: any, " ++
            "input?: boolean|{{ value?: string, placeholder?: string }} }}\n" ++
            "---@alias jig.Question {{ header?: string, text?: jig.Segment, options: jig.Option[], " ++
            "multiple?: boolean, selected?: integer|integer[] }}\n" ++
            "---@alias jig.Dialog {{ id: integer, close: fun(self: jig.Dialog), " ++
            "wait: fun(self: jig.Dialog): any[]? }}\n" ++
            "---@param spec {{ items: jig.Question[], activity?: string, " ++
            "execute?: fun(ctx: table, answer: any[]?): string? }}\n" ++
            "---@return jig.Dialog\n" ++
            "function jig.ui.dialog(spec) end\n" ++
            "---@type {{ id?: string, session?: string, parent?: string, name?: string, " ++
            "model?: string, thinking?: string, cwd?: string }}\n" ++
            "jig.agent = {{}}\n" ++
            "---@alias jig.CatalogEntry " ++
            "{{ name: string, description: string, signature: string, constraints?: string }}\n" ++
            "---@param opts? {{ limit?: integer, prefix?: string }}\n" ++
            "---@return jig.CatalogEntry[]\n" ++
            "function jig.catalog.search(query, opts) end\n" ++
            "---@return {{ name: string, description: string, signature: string, parameters: table, " ++
            "result?: table }}?\n" ++
            "function jig.catalog.describe(name) end\n" ++
            "---@return jig.CatalogEntry[]\n" ++
            "function jig.catalog.list(prefix) end\n" ++
            "---@param prefix? string\n" ++
            "---@return {{ added: integer, removed: integer, total: integer, changed: boolean }}? result, " ++
            "string? err\n" ++
            "function jig.catalog.refresh(prefix) end\n",
        .{ mem_text, limits.calls, limits.model_calls, store_text, out_text, limits.output_lines },
    );

    var namespaces: std.array_hash_map.String(u32) = .empty;
    var result_types = try collectResultTypes(arena, offered);

    for (offered.keys(), offered.values()) |name, def| {
        if (!def.visibility.inLua()) continue;
        if (!def.collapse) {
            try appendToolSignature(arena, try protocol.dottedToolName(arena, name), def, &out, &result_types);
            continue;
        }
        const sep = std.mem.find(u8, name, "__") orelse continue;
        const entry = try namespaces.getOrPut(arena, name[0..sep]);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
    }
    try out.appendSlice(arena, "```");

    if (namespaces.count() > 0) {
        const Order = struct {
            names: []const []const u8,

            const Self = @This();

            pub fn lessThan(self: Self, a: usize, b: usize) bool {
                return std.mem.lessThan(u8, self.names[a], self.names[b]);
            }
        };
        namespaces.sortUnstable(Order{ .names = namespaces.keys() });
        try out.appendSlice(
            arena,
            "\n\nAdditional tools available via `jig.tools` (use `jig.catalog.search` or `jig.catalog.list` " ++
                "before calling):\n",
        );
        for (namespaces.keys(), namespaces.values()) |name, count| {
            const noun = if (count == 1) "tool" else "tools";
            if (isLuaIdentifier(name)) {
                try out.print(arena, "- jig.tools.{s} ({d} {s})\n", .{ name, count, noun });
            } else {
                try out.print(arena, "- jig.tools[\"{s}\"] ({d} {s})\n", .{ name, count, noun });
            }
        }
    }
    return out.items;
}

const max_doc_summary_bytes = 240;

fn luaParametersJson(def: tools.Definition) []const u8 {
    return if (def.lua_parameters_json.len > 0) def.lua_parameters_json else def.parameters_json;
}

/// Tracks shared long result types and their emitted aliases.
const ResultTypes = struct {
    counts: std.array_hash_map.String(usize) = .empty,
    aliases: std.array_hash_map.String([]const u8) = .empty,
};

fn collectResultTypes(arena: Allocator, offered: tools.Set) Allocator.Error!ResultTypes {
    var result_types: ResultTypes = .{};
    for (offered.values()) |def| {
        if (!def.visibility.inLua() or def.collapse or def.result_json.len == 0) continue;
        const full = try formatResultType(arena, def.result_json);
        if (full.len < 64) continue;
        const entry = try result_types.counts.getOrPut(arena, full);
        if (entry.found_existing) entry.value_ptr.* += 1 else entry.value_ptr.* = 1;
    }
    return result_types;
}

fn formatResultType(arena: Allocator, result_json: []const u8) Allocator.Error![]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, result_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "any",
    };
    return formatSchemaType(arena, parsed, 0);
}

fn appendToolSignature(
    arena: Allocator,
    name: []const u8,
    def: tools.Definition,
    out: *std.ArrayList(u8),
    result_types: ?*ResultTypes,
) Allocator.Error!void {
    const result_type: ?[]const u8 = if (def.result_json.len == 0)
        null
    else blk: {
        const full = try formatResultType(arena, def.result_json);
        break :blk try resultTypeName(arena, name, full, out, result_types);
    };
    const params_json = luaParametersJson(def);
    const param_info = rootParamType(arena, params_json) catch ParamInfo{
        .type_text = "table",
        .optional = true,
    };
    if (param_info.optional) {
        try out.print(arena, "---@param args? {s}\n", .{param_info.type_text});
    } else {
        try out.print(arena, "---@param args {s}\n", .{param_info.type_text});
    }
    if (def.callback) {
        const value_type = result_type orelse "table";
        try out.print(
            arena,
            "---@param callback? fun(value: {s}): any A returned value ends the call\n",
            .{value_type},
        );
    }
    const params = if (def.callback) "args, callback" else "args";
    if (result_type) |rt| {
        if (std.mem.eql(u8, rt, "any") or std.mem.eql(u8, rt, "nil")) {
            try out.print(arena, "---@return {s} result, string? err\n", .{rt});
        } else if (def.background) {
            try out.print(arena, "---@return ({s}|{{ job: integer, result?: any }})? result, string? err\n", .{rt});
        } else if (rt.len > 0 and rt[0] != '{' and std.mem.findScalar(u8, rt, '|') != null) {
            try out.print(arena, "---@return ({s})? result, string? err\n", .{rt});
        } else {
            try out.print(arena, "---@return {s}? result, string? err\n", .{rt});
        }
    } else {
        try out.appendSlice(arena, "---@return any result, string? err\n");
    }
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| {
        if (!isLuaIdentifier(part)) break;
    } else return out.print(arena, "function jig.tools.{s}({s}) end\n", .{ name, params });
    try out.appendSlice(arena, "jig.tools");
    parts.reset();
    while (parts.next()) |part| {
        if (isLuaIdentifier(part)) {
            try out.print(arena, ".{s}", .{part});
        } else {
            try out.append(arena, '[');
            try writeQuoted(arena, part, out);
            try out.append(arena, ']');
        }
    }
    try out.print(arena, " = function({s}) end\n", .{params});
}

/// Returns the type expression for tool `name`'s result, emitting a shared
/// `---@alias` before the tool's docblock for long repeated types.
fn resultTypeName(
    arena: Allocator,
    name: []const u8,
    full: []const u8,
    out: *std.ArrayList(u8),
    result_types: ?*ResultTypes,
) Allocator.Error![]const u8 {
    const seen = result_types orelse return full;
    if ((seen.counts.get(full) orelse 0) < 2) return full;
    if (seen.aliases.get(full)) |existing| return existing;
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| if (!isLuaIdentifier(part)) return full;
    const alias = try arena.print("jig.result.{s}", .{name});
    try seen.aliases.put(arena, full, alias);
    try out.print(arena, "---@alias {s} {s}\n", .{ alias, full });
    return alias;
}

fn summaryParagraph(description: []const u8, buf: *[max_doc_summary_bytes + 3]u8) ?[]const u8 {
    var len: usize = 0;
    var lines = std.mem.splitScalar(u8, description, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "```")) {
            if (len > 0) break;
            continue;
        }
        if (len > 0) {
            if (len >= max_doc_summary_bytes) {
                return appendEllipsis(buf, len);
            }
            buf[len] = ' ';
            len += 1;
        }
        const room = max_doc_summary_bytes - len;
        if (trimmed.len <= room) {
            @memcpy(buf[len .. len + trimmed.len], trimmed);
            len += trimmed.len;
        } else {
            const kept = trimmed[0..content.cut(trimmed, room)];
            @memcpy(buf[len .. len + kept.len], kept);
            return appendEllipsis(buf, len + kept.len);
        }
    }
    return if (len > 0) buf[0..len] else null;
}

fn appendEllipsis(buf: *[max_doc_summary_bytes + 3]u8, raw_len: usize) []const u8 {
    var len = raw_len;
    while (len > 0 and buf[len - 1] == ' ') len -= 1;
    @memcpy(buf[len .. len + 3], "...");
    return buf[0 .. len + 3];
}

const ParamInfo = struct {
    type_text: []const u8,
    optional: bool,
    constraints: ?[]const u8 = null,
};

fn rootParamType(arena: Allocator, parameters_json: []const u8) !ParamInfo {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, parameters_json, .{}) catch {
        return .{ .type_text = "table", .optional = true };
    };
    if (parsed != .object) return .{ .type_text = "table", .optional = true };
    const obj = parsed.object;
    if (obj.get("anyOf") != null or obj.get("oneOf") != null or obj.get("allOf") != null) {
        return .{ .type_text = "table", .optional = true };
    }
    const props_val = obj.get("properties") orelse return .{ .type_text = "table", .optional = true };
    if (props_val != .object or props_val.object.count() == 0) {
        return .{ .type_text = "table", .optional = true };
    }
    const req = obj.get("required");
    const has_required = req != null and req.? == .array and req.?.array.items.len > 0;
    const text = try formatObjectSchema(arena, obj, 0);
    var constraints_buf: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    try collectConstraints(arena, obj, "", 0, &constraints_buf, &count);
    return .{
        .type_text = text,
        .optional = !has_required,
        .constraints = if (constraints_buf.items.len > 0) constraints_buf.items else null,
    };
}

const max_schema_depth = 3;
const max_object_fields = 24;
const max_constraints = 12;
const js_max_safe_int: i64 = 9007199254740991;

fn isUsefulBound(value: std.json.Value) bool {
    return switch (value) {
        .integer => |n| n != js_max_safe_int and n != -js_max_safe_int,
        .float => |f| std.math.isFinite(f) and
            f != @as(f64, @floatFromInt(js_max_safe_int)) and
            f != @as(f64, @floatFromInt(-js_max_safe_int)),
        else => false,
    };
}

fn writeBoundNumber(arena: Allocator, value: std.json.Value, out: *std.ArrayList(u8)) Allocator.Error!void {
    switch (value) {
        .integer => |n| try out.print(arena, "{d}", .{n}),
        .float => |f| try out.print(arena, "{d}", .{f}),
        else => {},
    }
}

fn formatNumericConstraint(arena: Allocator, obj: std.json.ObjectMap) Allocator.Error!?[]const u8 {
    const min = if (obj.get("minimum")) |v| (if (isUsefulBound(v)) v else null) else null;
    const max = if (obj.get("maximum")) |v| (if (isUsefulBound(v)) v else null) else null;
    const ex_min = if (obj.get("exclusiveMinimum")) |v| (if (isUsefulBound(v)) v else null) else null;
    const ex_max = if (obj.get("exclusiveMaximum")) |v| (if (isUsefulBound(v)) v else null) else null;
    if (min == null and max == null and ex_min == null and ex_max == null) return null;

    var buf: std.ArrayList(u8) = .empty;
    if (min) |lo| if (max) |hi| if (ex_min == null and ex_max == null) {
        try writeBoundNumber(arena, lo, &buf);
        try buf.appendSlice(arena, "..");
        try writeBoundNumber(arena, hi, &buf);
        return buf.items;
    };
    var parts: usize = 0;
    if (min) |v| {
        try buf.appendSlice(arena, ">=");
        try writeBoundNumber(arena, v, &buf);
        parts += 1;
    }
    if (ex_min) |v| {
        if (parts > 0) try buf.append(arena, ' ');
        try buf.append(arena, '>');
        try writeBoundNumber(arena, v, &buf);
        parts += 1;
    }
    if (max) |v| {
        if (parts > 0) try buf.append(arena, ' ');
        try buf.appendSlice(arena, "<=");
        try writeBoundNumber(arena, v, &buf);
        parts += 1;
    }
    if (ex_max) |v| {
        if (parts > 0) try buf.append(arena, ' ');
        try buf.append(arena, '<');
        try writeBoundNumber(arena, v, &buf);
    }
    return buf.items;
}

fn isUsefulLength(value: std.json.Value, min_allowed: i64) bool {
    return switch (value) {
        .integer => |n| n >= min_allowed and n < js_max_safe_int,
        else => false,
    };
}

fn formatLengthConstraint(arena: Allocator, obj: std.json.ObjectMap) Allocator.Error!?[]const u8 {
    const min = if (obj.get("minLength")) |v| (if (isUsefulLength(v, 1)) v.integer else null) else null;
    const max = if (obj.get("maxLength")) |v| (if (isUsefulLength(v, 0)) v.integer else null) else null;
    if (min == null and max == null) return null;
    if (min) |lo| if (max) |hi| return try arena.print("{d}..{d} chars", .{ lo, hi });
    if (min) |lo| return try arena.print(">={d} chars", .{lo});
    if (max) |hi| return try arena.print("<={d} chars", .{hi});
    return null;
}

fn collectConstraints(
    arena: Allocator,
    obj: std.json.ObjectMap,
    prefix: []const u8,
    depth: usize,
    out: *std.ArrayList(u8),
    count: *usize,
) Allocator.Error!void {
    if (depth >= max_schema_depth or count.* >= max_constraints) return;
    const props_val = obj.get("properties") orelse return;
    if (props_val != .object) return;
    var it = props_val.object.iterator();
    while (it.next()) |entry| {
        if (count.* >= max_constraints) return;
        const field_val = entry.value_ptr.*;
        if (field_val != .object) continue;
        const field_name = entry.key_ptr.*;
        const path = if (prefix.len == 0)
            field_name
        else
            try arena.print("{s}.{s}", .{ prefix, field_name });
        if (try formatNumericConstraint(arena, field_val.object)) |bound| {
            if (out.items.len > 0) try out.appendSlice(arena, ", ");
            try out.print(arena, "{s}: {s}", .{ path, bound });
            count.* += 1;
        }
        if (count.* < max_constraints) {
            if (try formatLengthConstraint(arena, field_val.object)) |bound| {
                if (out.items.len > 0) try out.appendSlice(arena, ", ");
                try out.print(arena, "{s}: {s}", .{ path, bound });
                count.* += 1;
            }
        }
        try collectConstraints(arena, field_val.object, path, depth + 1, out, count);
    }
}

fn formatObjectSchema(arena: Allocator, obj: std.json.ObjectMap, depth: usize) Allocator.Error![]const u8 {
    if (depth >= max_schema_depth) return "table";
    if (obj.get("anyOf") != null or obj.get("oneOf") != null or obj.get("allOf") != null) return "table";
    const props_val = obj.get("properties") orelse return "table";
    if (props_val != .object or props_val.object.count() == 0) return "table";
    const props = props_val.object;

    const required_val = obj.get("required");
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "{ ");
    var it = props.iterator();
    var shown: usize = 0;
    var elided = false;
    while (it.next()) |entry| {
        const field_name = entry.key_ptr.*;
        const required = isRequiredField(required_val, field_name);
        if (!required and shown >= max_object_fields) {
            elided = true;
            continue;
        }

        if (shown > 0) try buf.appendSlice(arena, ", ");
        shown += 1;
        if (isLuaIdentifier(field_name)) {
            try buf.appendSlice(arena, field_name);
        } else {
            try buf.append(arena, '[');
            try writeQuoted(arena, field_name, &buf);
            try buf.append(arena, ']');
        }
        if (!required) try buf.append(arena, '?');
        try buf.appendSlice(arena, ": ");
        try buf.appendSlice(arena, try formatSchemaType(arena, entry.value_ptr.*, depth + 1));
    }
    if (elided) try buf.appendSlice(arena, ", ...");
    try buf.appendSlice(arena, " }");
    return buf.items;
}

fn isRequiredField(required_val: ?std.json.Value, name: []const u8) bool {
    const val = required_val orelse return false;
    if (val != .array) return false;
    for (val.array.items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, name)) return true;
    }
    return false;
}

fn formatSchemaType(arena: Allocator, value: std.json.Value, depth: usize) Allocator.Error![]const u8 {
    if (value != .object) return "any";
    const obj = value.object;
    if (obj.get("anyOf") orelse obj.get("oneOf")) |members| {
        if (members != .array) return "table";
        var union_types: Union = .{};
        for (members.array.items) |member| {
            try union_types.add(arena, try formatSchemaType(arena, member, depth));
        }
        return union_types.format(arena);
    }
    if (obj.get("allOf")) |members| {
        if (members == .array and members.array.items.len == 1) {
            return formatSchemaType(arena, members.array.items[0], depth);
        }
        return "table";
    }
    if (obj.get("const")) |const_val| {
        if (try formatLiteral(arena, const_val)) |formatted| return formatted;
    }
    if (obj.get("enum")) |enum_val| {
        if (enum_val == .array and enum_val.array.items.len > 0 and enum_val.array.items.len <= 10) {
            if (try formatEnum(arena, enum_val.array.items)) |formatted| return formatted;
        }
    }
    const kind_val = obj.get("type") orelse return if (obj.count() == 0) "any" else "table";
    switch (kind_val) {
        .string => |kind| return formatKind(arena, obj, kind, depth),
        .array => |kinds| {
            var union_types: Union = .{};
            for (kinds.items) |kind| {
                if (kind != .string) return "table";
                try union_types.add(arena, try formatKind(arena, obj, kind.string, depth));
            }
            return union_types.format(arena);
        },
        else => return "table",
    }
}

fn formatKind(arena: Allocator, obj: std.json.ObjectMap, kind: []const u8, depth: usize) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, kind, "string")) return "string";
    if (std.mem.eql(u8, kind, "integer")) return "integer";
    if (std.mem.eql(u8, kind, "number")) return "number";
    if (std.mem.eql(u8, kind, "boolean")) return "boolean";
    if (std.mem.eql(u8, kind, "null")) return "nil";
    if (std.mem.eql(u8, kind, "object")) return formatObjectSchema(arena, obj, depth);
    if (std.mem.eql(u8, kind, "array")) {
        if (depth >= max_schema_depth) return "table";
        const items = obj.get("items") orelse return "table";
        const elem = try formatSchemaType(arena, items, depth + 1);
        if (std.mem.eql(u8, elem, "table") or std.mem.eql(u8, elem, "any")) return "table";
        if (std.mem.findAny(u8, elem, "|{ ") != null) return arena.print("({s})[]", .{elem});
        return arena.print("{s}[]", .{elem});
    }
    return "table";
}

/// The members of a schema union. A `nil` member makes the union optional.
const Union = struct {
    types: std.ArrayList([]const u8) = .empty,
    nullable: bool = false,

    fn add(self: *Union, arena: Allocator, text: []const u8) Allocator.Error!void {
        if (std.mem.eql(u8, text, "nil")) {
            self.nullable = true;
            return;
        }
        for (self.types.items) |existing| {
            if (std.mem.eql(u8, existing, text)) return;
        }
        try self.types.append(arena, text);
    }

    fn format(self: Union, arena: Allocator) Allocator.Error![]const u8 {
        if (self.types.items.len == 0) return if (self.nullable) "nil" else "table";
        const joined = try std.mem.join(arena, "|", self.types.items);
        if (!self.nullable) return joined;
        const single = self.types.items[0];
        const grouped = self.types.items.len > 1 or
            (single[0] != '{' and std.mem.findScalar(u8, single, '|') != null);
        if (grouped) return arena.print("({s})?", .{joined});
        return arena.print("{s}?", .{joined});
    }
};

fn formatLiteral(arena: Allocator, item: std.json.Value) Allocator.Error!?[]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    switch (item) {
        .string => |s| try writeQuoted(arena, s, &buf),
        .integer => |n| try buf.print(arena, "{d}", .{n}),
        .float => |f| try buf.print(arena, "{d}", .{f}),
        .bool => |b| try buf.appendSlice(arena, if (b) "true" else "false"),
        .null => try buf.appendSlice(arena, "nil"),
        else => return null,
    }
    return buf.items;
}

fn formatEnum(arena: Allocator, items: []const std.json.Value) Allocator.Error!?[]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (items, 0..) |item, index| {
        if (index > 0) try buf.append(arena, '|');
        const formatted = (try formatLiteral(arena, item)) orelse return null;
        if (std.mem.eql(u8, formatted, "nil")) return null;
        try buf.appendSlice(arena, formatted);
    }
    return buf.items;
}

fn writeQuoted(arena: Allocator, text: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    try out.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, text, .{}));
}

fn isLuaIdentifier(text: []const u8) bool {
    if (text.len == 0 or !(std.ascii.isAlphabetic(text[0]) or text[0] == '_')) return false;
    for (text[1..]) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return false;
    const keywords = [_][]const u8{
        "and",      "break",  "do",     "else", "elseif", "end",   "false", "for",
        "function", "global", "goto",   "if",   "in",     "local", "nil",   "not",
        "or",       "repeat", "return", "then", "true",   "until", "while",
    };
    for (keywords) |keyword| if (std.mem.eql(u8, text, keyword)) return false;
    return true;
}

fn firstLine(script: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

var tool_call_tag: u8 = 0;
var sleep_call_tag: u8 = 0;
var model_call_tag: u8 = 0;
var transcribe_call_tag: u8 = 0;
var classify_call_tag: u8 = 0;
var batch_call_tag: u8 = 0;
var async_op_tag: u8 = 0;
var pool_canceled_tag: u8 = 0;
var dialog_wait_tag: u8 = 0;
var watch_call_tag: u8 = 0;

fn dupeChatRequest(arena: Allocator, req: provider.ChatRequest) Allocator.Error!provider.ChatRequest {
    const messages = try arena.alloc(provider.Message, req.messages.len);
    for (req.messages, 0..) |msg, idx| {
        messages[idx] = switch (msg) {
            .user => |u| .{ .user = .{ .text = try arena.dupe(u8, u.text) } },
            .assistant => |a| .{ .assistant = .{ .text = try arena.dupe(u8, a.text), .tool_calls = &.{} } },
            else => unreachable,
        };
    }
    var copy: provider.ChatRequest = undefined;
    inline for (comptime std.meta.tags(std.meta.FieldEnum(provider.ChatRequest))) |tag| {
        @field(copy, @tagName(tag)) = switch (tag) {
            .model => try arena.dupe(u8, req.model),
            .system => try arena.dupe(u8, req.system),
            .messages => messages,
            .thinking => req.thinking,
            .max_output => req.max_output,
            .schema => if (req.schema) |raw| try arena.dupe(u8, raw) else null,
            .timeout_ns => req.timeout_ns,
            .agent => req.agent,
            .abort => req.abort,
            .cancel => req.cancel,
        };
    }
    return copy;
}

fn dupeChatOutcome(arena: Allocator, outcome: provider.ChatOutcome) Allocator.Error!provider.ChatOutcome {
    return switch (outcome) {
        .ok => |reply| blk: {
            var copy: provider.ChatReply = undefined;
            inline for (comptime std.meta.tags(std.meta.FieldEnum(provider.ChatReply))) |tag| {
                @field(copy, @tagName(tag)) = switch (tag) {
                    .text => try arena.dupe(u8, reply.text),
                    .data => if (reply.data != null) try parseReplyData(arena, reply.text) else null,
                    .thinking => try arena.dupe(u8, reply.thinking),
                    .finish => reply.finish,
                    .model => try arena.dupe(u8, reply.model),
                    .usage => reply.usage,
                };
            }
            break :blk .{ .ok = copy };
        },
        .err => |msg| .{ .err = try arena.dupe(u8, msg) },
        .oom => .oom,
    };
}

/// Decodes reply text that was valid JSON when received.
fn parseReplyData(arena: Allocator, text: []const u8) Allocator.Error!std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .allocate = .alloc_always }) catch |err|
        switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable,
        };
}

fn dupeTranscribeRequest(
    arena: Allocator,
    req: provider.TranscribeRequest,
) Allocator.Error!provider.TranscribeRequest {
    const terms = try arena.alloc([]const u8, req.terms.len);
    for (req.terms, 0..) |term, idx| terms[idx] = try arena.dupe(u8, term);
    var copy: provider.TranscribeRequest = undefined;
    inline for (comptime std.meta.tags(std.meta.FieldEnum(provider.TranscribeRequest))) |tag| {
        @field(copy, @tagName(tag)) = switch (tag) {
            .model => if (req.model) |m| try arena.dupe(u8, m) else null,
            .data => try arena.dupe(u8, req.data),
            .media_type => try arena.dupe(u8, req.media_type),
            .language => if (req.language) |l| try arena.dupe(u8, l) else null,
            .terms => terms,
            .prompt => if (req.prompt) |p| try arena.dupe(u8, p) else null,
            .timeout_ns => req.timeout_ns,
            .abort => req.abort,
            .cancel => req.cancel,
        };
    }
    return copy;
}

fn dupeTranscribeOutcome(
    arena: Allocator,
    outcome: provider.TranscribeOutcome,
) Allocator.Error!provider.TranscribeOutcome {
    return switch (outcome) {
        .ok => |reply| .{ .ok = .{
            .text = try arena.dupe(u8, reply.text),
            .model = try arena.dupe(u8, reply.model),
        } },
        .err => |msg| .{ .err = try arena.dupe(u8, msg) },
        .oom => .oom,
    };
}

const PoolSubmit = struct {
    token: u32,
    canceled: bool = false,
    payload: Payload,

    const Payload = union(enum) {
        tool: struct { name: []const u8, args_json: []const u8 },
        sleep: f64,
        model: provider.ChatRequest,
        transcribe: provider.TranscribeRequest,
        classify: provider.ClassifyRequest.Query,
        /// The next step of a call with a callback.
        watch: Watch,
        dialog: u32,
    };
};

/// A call that passes values to a callback of the script.
const Watch = union(enum) {
    json: *JsonCall,
    staged: *StagedCall,

    const Step = union(enum) {
        json: JsonCall.Step,
        staged: StagedCall.Step,
    };

    fn next(self: Watch, arena: Allocator, restart: ?*tools.Call.RestartPoint) Allocator.Error!Step {
        return switch (self) {
            inline else => |call, tag| @unionInit(Step, @tagName(tag), try call.next(arena, restart)),
        };
    }

    fn cancel(self: Watch) void {
        switch (self) {
            inline else => |call| call.cancel(),
        }
    }

    fn aborted(self: Watch) Step {
        return switch (self) {
            inline else => |_, tag| @unionInit(Step, @tagName(tag), .aborted),
        };
    }

    fn allocator(self: Watch) Allocator {
        return switch (self) {
            inline else => |call| call.gpa,
        };
    }
};

const PoolReply = struct {
    token: u32,
    payload: Payload,

    const Payload = union(enum) {
        tool: tools.Result,
        sleep: bool,
        model: provider.ChatOutcome,
        transcribe: provider.TranscribeOutcome,
        classify: provider.ClassifyOutcome,
        watch: Watch.Step,
        dialog: struct { id: u32, answer: dialogs.Answer, canceled: bool },
    };
};

const PoolSlot = struct {
    token: u32 = 0,
    kind: enum { tool, sleep, model, transcribe, classify, watch, dialog } = .tool,
    call_id: []const u8 = "",
    name: []const u8 = "",
    args_json: []const u8 = "",
    sleep_seconds: f64 = 0,
    sleep_ok: bool = false,
    model_req: provider.ChatRequest = undefined,
    model_outcome: provider.ChatOutcome = .{ .err = "" },
    transcribe_req: provider.TranscribeRequest = undefined,
    transcribe_outcome: provider.TranscribeOutcome = .{ .err = "" },
    classify_query: provider.ClassifyRequest.Query = undefined,
    classify_outcome: provider.ClassifyOutcome = .{ .err = "" },
    watched: Watch = undefined,
    watch_step: Watch.Step = undefined,
    dialog_id: u32 = 0,
    dialog_answer: dialogs.Answer = .cancel,
    arena: std.heap.ArenaAllocator = undefined,
    result: tools.Result = .{ .text = "" },
    oom: bool = false,
    cancel: Latch = .{},
    on_parent: Latch.Listener = .{},
    listened: bool = false,
};

const ToolPool = struct {
    runner: *Runner,
    cancel_abort: ?*Latch,
    deadline: ?std.Io.Timestamp,
    gpa: ?Allocator,
    slots: [max_concurrent_calls]PoolSlot = undefined,
    slot_used: [max_concurrent_calls]bool = @splat(false),
    active: usize = 0,
    queued: std.ArrayList(PoolSubmit) = .empty,
    queued_head: usize = 0,
    done_buf: [max_concurrent_calls]u8 = undefined,
    done_queue: std.Io.Queue(u8) = undefined,
    group: std.Io.Group = .init,

    fn init(self: *ToolPool, runner: *Runner, cancel_abort: ?*Latch, deadline: ?std.Io.Timestamp) void {
        self.* = .{
            .runner = runner,
            .cancel_abort = cancel_abort,
            .deadline = deadline,
            .gpa = runner.ctx.env.gpa,
        };
        self.done_queue = .init(&self.done_buf);
    }

    fn deinit(self: *ToolPool) void {
        const io = self.runner.ctx.env.io;
        if (self.active > 0) {
            for (&self.slots, self.slot_used) |*slot, used| {
                if (!used) continue;
                slot.cancel.set(io);
                if (slot.kind == .watch) slot.watched.cancel();
            }
            if (self.cancel_abort) |abort| abort.set(io);
            self.group.cancel(io);
        } else {
            self.group.await(io) catch |err| switch (err) {
                error.Canceled => io.recancel(),
            };
        }
        for (&self.slots, self.slot_used) |*slot, used| {
            if (!used) continue;
            if (slot.listened) {
                self.runner.ctx.call.abort.unlisten(io, &slot.on_parent);
                slot.listened = false;
            }
            slot.arena.deinit();
        }
        self.slot_used = @splat(false);
        self.active = 0;
        self.queued.deinit(self.runner.arena);
        self.* = undefined;
    }

    fn cancelToken(self: *ToolPool, token: u32) void {
        const io = self.runner.ctx.env.io;
        for (self.queued.items[self.queued_head..]) |*item| {
            if (item.token == token) {
                item.canceled = true;
                if (item.payload == .watch) item.payload.watch.cancel();
                return;
            }
        }
        for (&self.slots, self.slot_used) |*slot, used| {
            if (used and slot.token == token) {
                slot.cancel.set(io);
                if (slot.kind == .watch) slot.watched.cancel();
                return;
            }
        }
    }

    fn attachSlotAbort(self: *ToolPool, slot: *PoolSlot) void {
        slot.cancel = .{};
        slot.on_parent = .{ .latch = &slot.cancel };
        self.runner.ctx.call.abort.listen(self.runner.ctx.env.io, &slot.on_parent);
        slot.listened = true;
    }

    fn step(self: *ToolPool, reply_arena: Allocator, submitted: []const PoolSubmit) Allocator.Error![]const PoolReply {
        const queue_arena = self.runner.arena;
        if (self.queued_head == self.queued.items.len) {
            self.queued.clearRetainingCapacity();
            self.queued_head = 0;
        }
        for (submitted) |item| {
            try self.queued.append(queue_arena, .{
                .token = item.token,
                .payload = switch (item.payload) {
                    .tool => |call| .{ .tool = .{
                        .name = try queue_arena.dupe(u8, call.name),
                        .args_json = try queue_arena.dupe(u8, call.args_json),
                    } },
                    .sleep => |seconds| .{ .sleep = seconds },
                    .model => |req| .{ .model = try dupeChatRequest(queue_arena, req) },
                    .transcribe => |req| .{ .transcribe = try dupeTranscribeRequest(queue_arena, req) },
                    .classify => |query| .{ .classify = try owned.dupe(queue_arena, query) },
                    .watch => |watched| .{ .watch = watched },
                    .dialog => |id| .{ .dialog = id },
                },
            });
        }

        var replies: std.ArrayList(PoolReply) = .empty;
        try self.dispatchQueued(reply_arena, &replies);
        if (replies.items.len > 0 or self.active == 0) {
            if (self.active > 0) try self.drainDone(reply_arena, &replies, 0);
            try self.dispatchQueued(reply_arena, &replies);
            return replies.items;
        }
        try self.drainDone(reply_arena, &replies, 1);
        try self.dispatchQueued(reply_arena, &replies);
        return replies.items;
    }

    fn drainActive(self: *ToolPool, reply_arena: Allocator) Allocator.Error!void {
        var replies: std.ArrayList(PoolReply) = .empty;
        while (self.active > 0) try self.drainDone(reply_arena, &replies, 1);
    }

    fn dispatchQueued(
        self: *ToolPool,
        reply_arena: Allocator,
        replies: *std.ArrayList(PoolReply),
    ) Allocator.Error!void {
        while (self.queued_head < self.queued.items.len) {
            if (self.runner.ctx.call.restart) |rp| if (rp.didYield()) break;
            const item = self.queued.items[self.queued_head];
            if (item.canceled or self.runner.ctx.call.abort.isSet()) {
                self.queued_head += 1;
                try replies.append(reply_arena, .{
                    .token = item.token,
                    .payload = switch (item.payload) {
                        .tool => |call| .{
                            .tool = refusal(self.runner.ctx, reply_arena, call.name, "interrupted"),
                        },
                        .sleep => .{ .sleep = false },
                        .model => .{ .model = .{ .err = "interrupted" } },
                        .transcribe => .{ .transcribe = .{ .err = "interrupted" } },
                        .classify => .{ .classify = .{ .err = "interrupted" } },
                        .watch => |watched| .{ .watch = watched.aborted() },
                        .dialog => |id| .{ .dialog = .{ .id = id, .answer = .cancel, .canceled = true } },
                    },
                });
                continue;
            }
            switch (item.payload) {
                .tool => |call| {
                    if (self.runner.calls_made >= self.runner.limits.calls) {
                        self.queued_head += 1;
                        const msg = try reply_arena.print(
                            "tool call limit reached ({d} calls per script)",
                            .{self.runner.limits.calls},
                        );
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .tool = refusal(self.runner.ctx, reply_arena, call.name, msg) },
                        });
                        continue;
                    }
                    const gpa = self.gpa orelse {
                        self.queued_head += 1;
                        const result = try self.runner.runToolCall(reply_arena, call.name, call.args_json);
                        try replies.append(reply_arena, .{ .token = item.token, .payload = .{ .tool = result } });
                        break;
                    };
                    if (self.active >= max_concurrent_calls) break;

                    const idx = self.findFreeSlot();
                    self.queued_head += 1;
                    self.runner.calls_made += 1;
                    var slot_arena: std.heap.ArenaAllocator = .init(gpa);
                    errdefer slot_arena.deinit();
                    const slot_alloc = slot_arena.allocator();
                    const call_id = try self.runner.nextChildId(slot_alloc);
                    self.slots[idx] = .{
                        .token = item.token,
                        .kind = .tool,
                        .call_id = call_id,
                        .name = try slot_alloc.dupe(u8, call.name),
                        .args_json = try slot_alloc.dupe(u8, call.args_json),
                        .arena = slot_arena,
                    };
                    self.attachSlotAbort(&self.slots[idx]);
                    self.slot_used[idx] = true;
                    self.active += 1;
                    const task_args = .{ self, idx };
                    self.group.concurrent(self.runner.ctx.env.io, runPoolSlot, task_args) catch
                        @call(.auto, runPoolSlot, task_args);
                },
                .sleep => |seconds| {
                    const gpa = self.gpa orelse {
                        self.queued_head += 1;
                        const ok = sleepAtRestartPoint(
                            self.runner.ctx.env.io,
                            seconds,
                            self.runner.ctx.call.abort,
                            self.runner.ctx.call.restart,
                        );
                        try replies.append(reply_arena, .{ .token = item.token, .payload = .{ .sleep = ok } });
                        break;
                    };
                    if (self.active >= max_concurrent_calls) break;

                    const idx = self.findFreeSlot();
                    self.queued_head += 1;
                    self.slots[idx] = .{
                        .token = item.token,
                        .kind = .sleep,
                        .sleep_seconds = seconds,
                        .arena = .init(gpa),
                    };
                    self.attachSlotAbort(&self.slots[idx]);
                    self.slot_used[idx] = true;
                    self.active += 1;
                    const task_args = .{ self, idx };
                    self.group.concurrent(self.runner.ctx.env.io, runPoolSlot, task_args) catch
                        @call(.auto, runPoolSlot, task_args);
                },
                .watch => |watched| {
                    if (self.active >= max_concurrent_calls) break;
                    const idx = self.findFreeSlot();
                    self.queued_head += 1;
                    self.slots[idx] = .{
                        .token = item.token,
                        .kind = .watch,
                        .watched = watched,
                        .arena = .init(watched.allocator()),
                    };
                    self.attachSlotAbort(&self.slots[idx]);
                    self.slot_used[idx] = true;
                    self.active += 1;
                    const task_args = .{ self, idx };
                    self.group.concurrent(self.runner.ctx.env.io, runPoolSlot, task_args) catch
                        @call(.auto, runPoolSlot, task_args);
                },
                .model => |raw_req| {
                    const rt = self.runner.ctx.runtime orelse {
                        self.queued_head += 1;
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .model = .{ .err = "model calls are not available here" } },
                        });
                        continue;
                    };
                    if (!rt.hasModelText()) {
                        self.queued_head += 1;
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .model = .{ .err = "model calls are not available here" } },
                        });
                        continue;
                    }
                    const gpa = self.gpa orelse {
                        self.queued_head += 1;
                        const outcome = try self.runner.runModelText(reply_arena, raw_req);
                        try replies.append(reply_arena, .{ .token = item.token, .payload = .{ .model = outcome } });
                        break;
                    };
                    if (self.active >= max_concurrent_calls) break;
                    self.queued_head += 1;
                    if (try self.runner.countModelCall(reply_arena)) |msg| {
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .model = .{ .err = msg } },
                        });
                        continue;
                    }
                    const idx = self.findFreeSlot();
                    var slot_arena: std.heap.ArenaAllocator = .init(gpa);
                    errdefer slot_arena.deinit();
                    var req = try dupeChatRequest(slot_arena.allocator(), raw_req);
                    req.agent = self.runner.ctx.env.metadata.agent_id;
                    self.slots[idx] = .{
                        .token = item.token,
                        .kind = .model,
                        .model_req = req,
                        .arena = slot_arena,
                    };
                    self.attachSlotAbort(&self.slots[idx]);
                    self.slots[idx].model_req.abort = &self.slots[idx].cancel;
                    self.slots[idx].model_req.cancel = null;
                    self.slot_used[idx] = true;
                    self.active += 1;
                    const task_args = .{ self, idx };
                    self.group.concurrent(self.runner.ctx.env.io, runPoolSlot, task_args) catch
                        @call(.auto, runPoolSlot, task_args);
                },
                .transcribe => |raw_req| {
                    const rt = self.runner.ctx.runtime orelse {
                        self.queued_head += 1;
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .transcribe = .{ .err = "transcription is not available here" } },
                        });
                        continue;
                    };
                    if (!rt.hasModelTranscribe()) {
                        self.queued_head += 1;
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .transcribe = .{ .err = "transcription is not available here" } },
                        });
                        continue;
                    }
                    const gpa = self.gpa orelse {
                        self.queued_head += 1;
                        const outcome = try self.runner.runModelTranscribe(reply_arena, raw_req);
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .transcribe = outcome },
                        });
                        break;
                    };
                    if (self.active >= max_concurrent_calls) break;
                    self.queued_head += 1;
                    if (try self.runner.countModelCall(reply_arena)) |msg| {
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .transcribe = .{ .err = msg } },
                        });
                        continue;
                    }
                    const idx = self.findFreeSlot();
                    var slot_arena: std.heap.ArenaAllocator = .init(gpa);
                    errdefer slot_arena.deinit();
                    const req = try dupeTranscribeRequest(slot_arena.allocator(), raw_req);
                    self.slots[idx] = .{
                        .token = item.token,
                        .kind = .transcribe,
                        .transcribe_req = req,
                        .arena = slot_arena,
                    };
                    self.attachSlotAbort(&self.slots[idx]);
                    self.slots[idx].transcribe_req.abort = &self.slots[idx].cancel;
                    self.slots[idx].transcribe_req.cancel = null;
                    self.slot_used[idx] = true;
                    self.active += 1;
                    const task_args = .{ self, idx };
                    self.group.concurrent(self.runner.ctx.env.io, runPoolSlot, task_args) catch
                        @call(.auto, runPoolSlot, task_args);
                },
                .classify => |query| {
                    const rt = self.runner.ctx.runtime orelse {
                        self.queued_head += 1;
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .classify = .{ .err = "classification is not available here" } },
                        });
                        continue;
                    };
                    if (!rt.hasModelClassify()) {
                        self.queued_head += 1;
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .classify = .{ .err = "classification is not available here" } },
                        });
                        continue;
                    }
                    if (self.gpa != null and self.active >= max_concurrent_calls) break;
                    self.queued_head += 1;
                    if (try self.runner.countModelCall(reply_arena)) |problem| {
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .classify = .{ .err = problem } },
                        });
                        continue;
                    }
                    const gpa = self.gpa orelse {
                        const outcome = self.runner.classify(reply_arena, query, self.runner.ctx.call.abort);
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .classify = outcome },
                        });
                        break;
                    };
                    const idx = self.findFreeSlot();
                    var slot_arena: std.heap.ArenaAllocator = .init(gpa);
                    errdefer slot_arena.deinit();
                    const copy = try owned.dupe(slot_arena.allocator(), query);
                    self.slots[idx] = .{
                        .token = item.token,
                        .kind = .classify,
                        .classify_query = copy,
                        .arena = slot_arena,
                    };
                    self.attachSlotAbort(&self.slots[idx]);
                    self.slot_used[idx] = true;
                    self.active += 1;
                    const task_args = .{ self, idx };
                    self.group.concurrent(self.runner.ctx.env.io, runPoolSlot, task_args) catch
                        @call(.auto, runPoolSlot, task_args);
                },
                .dialog => |id| {
                    if (!self.runner.hasOpenDialogId(id)) {
                        self.queued_head += 1;
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .dialog = .{
                                .id = id,
                                .answer = .cancel,
                                .canceled = false,
                            } },
                        });
                        continue;
                    }
                    const gpa = self.gpa orelse {
                        self.queued_head += 1;
                        const answer: dialogs.Answer = if (self.runner.ctx.runtime) |rt|
                            try rt.dialogWait(
                                reply_arena,
                                id,
                                self.runner.ctx.call.abort,
                                self.deadline,
                                self.runner.ctx.call.restart,
                            )
                        else
                            .cancel;
                        try replies.append(reply_arena, .{
                            .token = item.token,
                            .payload = .{ .dialog = .{
                                .id = id,
                                .answer = answer,
                                .canceled = self.runner.ctx.call.abort.isSet(),
                            } },
                        });
                        break;
                    };
                    if (self.active >= max_concurrent_calls) break;
                    const idx = self.findFreeSlot();
                    self.queued_head += 1;
                    self.slots[idx] = .{
                        .token = item.token,
                        .kind = .dialog,
                        .dialog_id = id,
                        .arena = .init(gpa),
                    };
                    self.attachSlotAbort(&self.slots[idx]);
                    self.slot_used[idx] = true;
                    self.active += 1;
                    const task_args = .{ self, idx };
                    self.group.concurrent(self.runner.ctx.env.io, runPoolSlot, task_args) catch
                        @call(.auto, runPoolSlot, task_args);
                },
            }
        }
    }

    fn drainDone(
        self: *ToolPool,
        reply_arena: Allocator,
        replies: *std.ArrayList(PoolReply),
        min: usize,
    ) Allocator.Error!void {
        var indices: [max_concurrent_calls]u8 = undefined;
        const count = self.done_queue.getUncancelable(self.runner.ctx.env.io, &indices, min) catch unreachable;
        for (indices[0..count]) |idx| {
            std.debug.assert(self.slot_used[idx]);
            const slot = &self.slots[idx];
            defer {
                if (slot.listened) {
                    self.runner.ctx.call.abort.unlisten(self.runner.ctx.env.io, &slot.on_parent);
                    slot.listened = false;
                }
                slot.arena.deinit();
                self.slot_used[idx] = false;
                self.active -= 1;
            }
            if (slot.oom) return error.OutOfMemory;
            switch (slot.kind) {
                .tool => {
                    const duped = try owned.dupe(reply_arena, slot.result);
                    try replies.append(reply_arena, .{ .token = slot.token, .payload = .{ .tool = duped } });
                },
                .sleep => {
                    try replies.append(reply_arena, .{ .token = slot.token, .payload = .{ .sleep = slot.sleep_ok } });
                },
                .model => {
                    const duped = try dupeChatOutcome(reply_arena, slot.model_outcome);
                    try replies.append(reply_arena, .{ .token = slot.token, .payload = .{ .model = duped } });
                },
                .transcribe => {
                    const duped = try dupeTranscribeOutcome(reply_arena, slot.transcribe_outcome);
                    try replies.append(reply_arena, .{ .token = slot.token, .payload = .{ .transcribe = duped } });
                },
                .classify => {
                    const duped = try owned.dupe(reply_arena, slot.classify_outcome);
                    try replies.append(reply_arena, .{ .token = slot.token, .payload = .{ .classify = duped } });
                },
                .watch => {
                    const duped = try owned.dupe(reply_arena, slot.watch_step);
                    try replies.append(reply_arena, .{ .token = slot.token, .payload = .{ .watch = duped } });
                },
                .dialog => {
                    const duped = try slot.dialog_answer.dupe(reply_arena);
                    try replies.append(reply_arena, .{
                        .token = slot.token,
                        .payload = .{ .dialog = .{
                            .id = slot.dialog_id,
                            .answer = duped,
                            .canceled = slot.cancel.isSet(),
                        } },
                    });
                },
            }
        }
    }

    fn findFreeSlot(self: *const ToolPool) u8 {
        for (self.slot_used, 0..) |used, idx| {
            if (!used) return @intCast(idx);
        }
        unreachable;
    }
};

fn runPoolSlot(pool: *ToolPool, idx: u8) void {
    const slot = &pool.slots[idx];
    const io = pool.runner.ctx.env.io;
    switch (slot.kind) {
        .tool => {
            var ctx = pool.runner.ctx;
            ctx.call.callback = null;
            ctx.call.abort = &slot.cancel;
            slot.result = executeNestedCall(
                ctx,
                slot.arena.allocator(),
                slot.call_id,
                slot.name,
                slot.args_json,
            ) catch {
                slot.oom = true;
                pool.done_queue.putOneUncancelable(io, idx) catch unreachable;
                return;
            };
        },
        .sleep => {
            slot.sleep_ok = sleepAtRestartPoint(
                io,
                slot.sleep_seconds,
                &slot.cancel,
                pool.runner.ctx.call.restart,
            );
        },
        .model => {
            const rt = pool.runner.ctx.runtime.?;
            slot.model_outcome = rt.modelText(slot.arena.allocator(), slot.model_req);
        },
        .transcribe => {
            const rt = pool.runner.ctx.runtime orelse unreachable;
            slot.transcribe_outcome = rt.modelTranscribe(slot.arena.allocator(), slot.transcribe_req);
        },
        .classify => {
            slot.classify_outcome = pool.runner.classify(slot.arena.allocator(), slot.classify_query, &slot.cancel);
        },
        .watch => {
            slot.watch_step = slot.watched.next(slot.arena.allocator(), pool.runner.ctx.call.restart) catch {
                slot.oom = true;
                pool.done_queue.putOneUncancelable(io, idx) catch unreachable;
                return;
            };
        },
        .dialog => {
            slot.dialog_answer = if (pool.runner.ctx.runtime) |rt|
                rt.dialogWait(
                    slot.arena.allocator(),
                    slot.dialog_id,
                    &slot.cancel,
                    pool.deadline,
                    pool.runner.ctx.call.restart,
                ) catch {
                    slot.oom = true;
                    pool.done_queue.putOneUncancelable(io, idx) catch unreachable;
                    return;
                }
            else
                .cancel;
        },
    }
    pool.done_queue.putOneUncancelable(io, idx) catch unreachable;
}

const Runner = struct {
    ctx: tools.Context,
    arena: Allocator,
    backing_gpa: Allocator,
    scratch: std.heap.ArenaAllocator,
    vm: *lua.Vm,
    limits: Limits,
    output: std.ArrayList(u8) = .empty,
    images: std.ArrayList(tools.Image) = .empty,
    binary_text: [128]u8 = undefined,
    printed_table: std.Io.Writer.Allocating,
    total_bytes: usize = 0,
    kept_lines: usize = 0,
    truncated: bool = false,
    line_capped: bool = false,
    format_truncated: bool = false,
    streamed: bool = false,
    last_byte_newline: bool = true,
    offered_tools: []const Offered = &.{},
    script: []const u8,
    call_seq: u32 = 0,
    calls_made: u32 = 0,
    model_calls_made: u32 = 0,
    open_dialogs_ref: i32 = lua.c.LUA_NOREF,
    open_dialog_ids: std.ArrayList(u32) = .empty,
    watched: JsonCall.List = .{},
    /// Calls of staged tools with a callback.
    staged_calls: StagedCall.List = .{},
    pool: ?*ToolPool = null,
    run_root_ref: i32 = lua.c.LUA_NOREF,
    managed_ref: i32 = lua.c.LUA_NOREF,
    error_thread: ?lua.State = null,
    error_thread_ref: i32 = lua.c.LUA_NOREF,
    missing_tool_buf: [256]u8 = undefined,
    missing_tool_len: usize = 0,
    missing_key_offset: usize = 0,

    fn clearMissingToolLookup(self: *Runner) void {
        self.missing_tool_len = 0;
        self.missing_key_offset = 0;
    }

    fn recordMissingToolLookup(self: *Runner, prefix: []const u8, key: []const u8) void {
        if (key.len == 0) {
            self.clearMissingToolLookup();
            return;
        }
        if (prefix.len == 0) {
            if (key.len > self.missing_tool_buf.len) {
                self.clearMissingToolLookup();
                return;
            }
            @memcpy(self.missing_tool_buf[0..key.len], key);
            self.missing_tool_len = key.len;
            self.missing_key_offset = 0;
            return;
        }
        const total = prefix.len + 1 + key.len;
        if (total > self.missing_tool_buf.len) {
            self.clearMissingToolLookup();
            return;
        }
        @memcpy(self.missing_tool_buf[0..prefix.len], prefix);
        self.missing_tool_buf[prefix.len] = '.';
        @memcpy(self.missing_tool_buf[prefix.len + 1 .. total], key);
        self.missing_tool_len = total;
        self.missing_key_offset = prefix.len + 1;
    }

    fn missingTool(self: *const Runner) []const u8 {
        return self.missing_tool_buf[0..self.missing_tool_len];
    }

    fn missingKey(self: *const Runner) []const u8 {
        return self.missing_tool_buf[self.missing_key_offset..self.missing_tool_len];
    }

    fn isManagedThread(self: *const Runner, state: lua.State) bool {
        if (self.managed_ref == lua.c.LUA_NOREF) return false;
        if (lua.c.lua_checkstack(state, 2) == 0) return false;
        _ = lua.c.lua_rawgeti(state, lua.c.LUA_REGISTRYINDEX, self.managed_ref);
        _ = lua.c.lua_pushthread(state);
        const ty = lua.c.lua_rawget(state, -2);
        lua.c.lua_pop(state, 2);
        return ty == lua.c.LUA_TTABLE;
    }

    fn closeOpenDialogs(self: *Runner) void {
        if (self.ctx.runtime) |rt| {
            for (self.open_dialog_ids.items) |id| rt.dialogClose(id);
        }
        self.open_dialog_ids.deinit(self.backing_gpa);
        self.open_dialog_ids = .empty;
    }

    fn hasOpenDialogId(self: *const Runner, id: u32) bool {
        for (self.open_dialog_ids.items) |entry| {
            if (entry == id) return true;
        }
        return false;
    }

    fn removeOpenDialogId(self: *Runner, id: u32) void {
        for (self.open_dialog_ids.items, 0..) |entry, idx| {
            if (entry == id) {
                _ = self.open_dialog_ids.swapRemove(idx);
                return;
            }
        }
    }

    fn install(self: *Runner, vm: *lua.Vm) lua.Error!void {
        try vm.protect(Runner, installProtected, self);
    }

    fn installProtected(vm: *lua.Vm, self: *Runner) void {
        const state = vm.state;
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaPrint, 1);
        lua.c.lua_setglobal(state, "print");

        wrapStringPatterns(state, self);

        lua.c.lua_createtable(state, 0, 18);

        lua.pushJsonTable(state);
        lua.c.lua_setfield(state, -2, "json");

        lua_content.pushTable(state);
        lua.c.lua_setfield(state, -2, "content");

        library.pushPlatformTable(state);
        lua.c.lua_setfield(state, -2, "platform");

        library.pushCryptoTable(state, &self.ctx.env.io);
        lua.c.lua_setfield(state, -2, "crypto");

        library.pushTimeTable(state, &self.ctx.env.io, luaTimeSleep, self);
        lua.c.lua_setfield(state, -2, "time");

        lua_store.pushRuntimeTable(state, &self.ctx.runtime);
        lua.c.lua_setfield(state, -2, "store");

        installUiTable(state, self);

        lua.c.lua_createtable(state, 0, 3);
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaModelsText, 1);
        lua.c.lua_setfield(state, -2, "text");
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaModelsTranscribe, 1);
        lua.c.lua_setfield(state, -2, "transcribe");
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaModelsClassify, 1);
        lua.c.lua_setfield(state, -2, "classify");
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaModelsList, 1);
        lua.c.lua_setfield(state, -2, "list");
        lua.c.lua_setfield(state, -2, "models");

        pushAgentMetadata(state, self.ctx.env.metadata);
        lua.c.lua_setfield(state, -2, "agent");

        lua.c.lua_createtable(state, 0, 2);
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaAgentsList, 1);
        lua.c.lua_setfield(state, -2, "list");
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaAgentsDefinitions, 1);
        lua.c.lua_setfield(state, -2, "definitions");
        lua.c.lua_setfield(state, -2, "agents");

        lua.c.lua_createtable(state, 0, 2);
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaJobsList, 1);
        lua.c.lua_setfield(state, -2, "list");
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaJobsGet, 1);
        lua.c.lua_setfield(state, -2, "get");
        lua.c.lua_setfield(state, -2, "jobs");

        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaHistory, 1);
        lua.c.lua_setfield(state, -2, "history");

        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaUsage, 1);
        lua.c.lua_setfield(state, -2, "usage");

        lua.push(state, .{
            .memory = self.limits.memory,
            .output_bytes = self.limits.output_bytes,
            .output_lines = self.limits.output_lines,
            .calls = self.limits.calls,
            .model_calls = self.limits.model_calls,
            .store_bytes = self.limits.store_bytes,
        });
        lua.c.lua_setfield(state, -2, "limits");

        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaProgress, 1);
        lua.c.lua_setfield(state, -2, "progress");

        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaPost, 1);
        lua.c.lua_setfield(state, -2, "post");

        self.pushToolsTable(state);
        lua.c.lua_setfield(state, -2, "tools");

        lua.c.lua_createtable(state, 0, 4);
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaCatalogSearch, 1);
        lua.c.lua_setfield(state, -2, "search");
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaCatalogDescribe, 1);
        lua.c.lua_setfield(state, -2, "describe");
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaCatalogList, 1);
        lua.c.lua_setfield(state, -2, "list");
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaCatalogRefresh, 1);
        lua.c.lua_setfield(state, -2, "refresh");
        lua.c.lua_setfield(state, -2, "catalog");

        const async_src =
            \\local tool_tag, sleep_tag, model_tag, transcribe_tag, classify_tag, watch_tag, dialog_tag, op_tag,
            \\  cancel_tag, step_pool, cancel_pool, set_err_thread = ...
            \\local select, type, error, tostring, pcall, pairs, setmetatable =
            \\  select, type, error, tostring, pcall, pairs, setmetatable
            \\local unpack = table.unpack
            \\local create, resume, status, running, yield, isyieldable, co_close =
            \\  coroutine.create, coroutine.resume, coroutine.status, coroutine.running,
            \\  coroutine.yield, coroutine.isyieldable, coroutine.close
            \\local max_live_tasks = 256
            \\local max_sleep_seconds = 1e9
            \\local managed = setmetatable({}, { __mode = "k" })
            \\local tasks_by_handle = setmetatable({}, { __mode = "k" })
            \\local next_token = 0
            \\
            \\local function error_text(val)
            \\  local ok, text = pcall(tostring, val)
            \\  if ok then return text end
            \\  return "<" .. type(val) .. ">"
            \\end
            \\
            \\local function is_descendant(task, ancestor)
            \\  local cur = task.parent
            \\  while cur do
            \\    if cur == ancestor then return true end
            \\    cur = cur.parent
            \\  end
            \\  return false
            \\end
            \\
            \\local cancel_task
            \\
            \\local function task_done(self)
            \\  local target = tasks_by_handle[self]
            \\  if not target then error("task:done: expected a jig.Task", 2) end
            \\  return target.phase == "done"
            \\end
            \\
            \\local function task_cancel(self)
            \\  local target = tasks_by_handle[self]
            \\  if not target then error("task:cancel: expected a jig.Task", 2) end
            \\  cancel_task(target)
            \\end
            \\
            \\local function push_outcome(target)
            \\  if target.ok then
            \\    return true, unpack(target.results, 1, target.results.n)
            \\  end
            \\  return false, target.err
            \\end
            \\
            \\local function task_wait(self)
            \\  local target = tasks_by_handle[self]
            \\  if not target then error("task:wait: expected a jig.Task", 2) end
            \\  local cur = managed[running()]
            \\  if not cur or not isyieldable() then error("task:wait: cannot wait here", 2) end
            \\  if cur.canceled then error("canceled", 0) end
            \\  if target == cur then error("task:wait: cannot wait on self", 2) end
            \\  if target.phase == "done" then return push_outcome(target) end
            \\  local ok, err = yield(op_tag, "wait", target)
            \\  if not ok then error(err, 0) end
            \\  return push_outcome(target)
            \\end
            \\
            \\local function task_close(self)
            \\  local target = tasks_by_handle[self]
            \\  if not target or target.phase == "done" then return end
            \\  cancel_task(target)
            \\  if target.phase == "done" then return end
            \\  local cur = managed[running()]
            \\  if not cur or not isyieldable() or target == cur then return end
            \\  local desc = is_descendant(target, cur)
            \\  if cur.canceled and not desc then return end
            \\  yield(op_tag, "close", target, desc)
            \\end
            \\
            \\local task_mt = {
            \\  __index = { wait = task_wait, cancel = task_cancel, done = task_done },
            \\  __close = task_close,
            \\}
            \\
            \\local async_tbl = {}
            \\
            \\function async_tbl.start(fn)
            \\  if type(fn) ~= "function" then
            \\    error("jig.async.start expects a function", 2)
            \\  end
            \\  local cur = managed[running()]
            \\  if not cur or not isyieldable() then
            \\    error("jig.async.start: cannot wait here", 2)
            \\  end
            \\  if cur.canceled then error("canceled", 0) end
            \\  local ok, res = yield(op_tag, "start", fn)
            \\  if not ok then error(res, 2) end
            \\  if cur.canceled then error("canceled", 0) end
            \\  return res
            \\end
            \\
            \\function async_tbl.waitany(...)
            \\  local n = select("#", ...)
            \\  if n == 0 then
            \\    error("jig.async.waitany expects at least one task", 2)
            \\  end
            \\  local cur = managed[running()]
            \\  if not cur or not isyieldable() then
            \\    error("jig.async.waitany: cannot wait here", 2)
            \\  end
            \\  if cur.canceled then error("canceled", 0) end
            \\  local targets = {}
            \\  local first_done = nil
            \\  for i = 1, n do
            \\    local h = select(i, ...)
            \\    local t = tasks_by_handle[h]
            \\    if not t then error("jig.async.waitany expects task arguments", 2) end
            \\    if t == cur then error("jig.async.waitany: cannot wait on self", 2) end
            \\    if t.phase == "done" and not first_done then first_done = h end
            \\    targets[i] = t
            \\  end
            \\  if first_done then return first_done end
            \\  local ok, winner = yield(op_tag, "waitany", targets)
            \\  if not ok then error(winner, 0) end
            \\  return winner
            \\end
            \\
            \\local function run_root(script_fn)
            \\  local ready = {}
            \\  local ready_head, ready_tail = 1, 0
            \\  local waiting_pool = {}
            \\  local waiting_tasks = {}
            \\  local all_tasks = {}
            \\  local inflight = 0
            \\  local live_tasks = 0
            \\  local submit = {}
            \\  local root_task
            \\
            \\  local function enqueue(task)
            \\    task.phase = "ready"
            \\    ready_tail = ready_tail + 1
            \\    ready[ready_tail] = task
            \\  end
            \\
            \\  local function wrap_child(fn)
            \\    return function()
            \\      local function pack_child(ok, ...)
            \\        if ok then
            \\          return true, { n = select("#", ...), ... }
            \\        end
            \\        return false, ...
            \\      end
            \\      return pack_child(pcall(fn))
            \\    end
            \\  end
            \\
            \\  local function make_task(fn, parent)
            \\    local co = create(parent and wrap_child(fn) or fn)
            \\    local handle = setmetatable({}, task_mt)
            \\    local task = {
            \\      handle = handle,
            \\      co = co,
            \\      parent = parent,
            \\      children = {},
            \\      child_count = 0,
            \\      phase = "ready",
            \\      started = false,
            \\      token = nil,
            \\      canceled = false,
            \\      ok = false,
            \\      results = nil,
            \\      err = nil,
            \\      raw_err = nil,
            \\      resume_args = nil,
            \\      resume_n = 0,
            \\      awaiting = nil,
            \\    }
            \\    tasks_by_handle[handle] = task
            \\    managed[co] = task
            \\    all_tasks[task] = true
            \\    return task
            \\  end
            \\
            \\  local complete_task
            \\  local finish_lua
            \\
            \\  cancel_task = function(task)
            \\    if task.phase == "done" or task.canceled then return end
            \\    task.canceled = true
            \\    if task.phase == "pool" and task.token then
            \\      cancel_pool(task.token)
            \\    end
            \\    for child in pairs(task.children) do
            \\      cancel_task(child)
            \\    end
            \\    if task.phase == "awaiting" and task.awaiting and not task.awaiting.ignore_cancel then
            \\      waiting_tasks[task] = nil
            \\      task.awaiting = nil
            \\      task.resume_args = { false, "canceled" }
            \\      task.resume_n = 2
            \\      enqueue(task)
            \\    end
            \\  end
            \\
            \\  complete_task = function(task)
            \\    if task.canceled and task ~= root_task then
            \\      task.ok = false
            \\      task.err = "canceled"
            \\      task.results = nil
            \\    end
            \\    task.phase = "done"
            \\    all_tasks[task] = nil
            \\    local to_wake = {}
            \\    for waiter in pairs(waiting_tasks) do
            \\      local aw = waiter.awaiting
            \\      if aw then
            \\        for i = 1, #aw.targets do
            \\          if aw.targets[i] == task then
            \\            to_wake[#to_wake + 1] = waiter
            \\            break
            \\          end
            \\        end
            \\      end
            \\    end
            \\    for i = 1, #to_wake do
            \\      local waiter = to_wake[i]
            \\      waiting_tasks[waiter] = nil
            \\      waiter.awaiting = nil
            \\      waiter.resume_args = { true, task.handle }
            \\      waiter.resume_n = 2
            \\      enqueue(waiter)
            \\    end
            \\    local p = task.parent
            \\    if p then
            \\      live_tasks = live_tasks - 1
            \\      p.children[task] = nil
            \\      p.child_count = p.child_count - 1
            \\      if p.phase == "draining" and p.child_count == 0 then
            \\        complete_task(p)
            \\      end
            \\    end
            \\  end
            \\
            \\  finish_lua = function(task, ok, value, raw_err)
            \\    managed[task.co] = nil
            \\    task.ok = ok
            \\    if ok then
            \\      task.results = value
            \\    else
            \\      task.err = value
            \\      task.raw_err = raw_err
            \\    end
            \\    if task.child_count > 0 then
            \\      task.phase = "draining"
            \\      for child in pairs(task.children) do
            \\        cancel_task(child)
            \\      end
            \\      if task.phase == "draining" and task.child_count == 0 then
            \\        complete_task(task)
            \\      end
            \\    else
            \\      complete_task(task)
            \\    end
            \\  end
            \\
            \\  local function submit_pool(task, entry)
            \\    if task.canceled and task ~= root_task then
            \\      task.resume_args = { cancel_tag }
            \\      task.resume_n = 1
            \\      enqueue(task)
            \\      return
            \\    end
            \\    next_token = next_token + 1
            \\    entry[1] = next_token
            \\    waiting_pool[next_token] = task
            \\    inflight = inflight + 1
            \\    task.phase = "pool"
            \\    task.token = next_token
            \\    submit[#submit + 1] = entry
            \\  end
            \\
            \\  local function resume_one(task)
            \\    if task.canceled and not task.started and task ~= root_task then
            \\      co_close(task.co)
            \\      finish_lua(task, false, "canceled", nil)
            \\      return
            \\    end
            \\    task.started = true
            \\    task.phase = "running"
            \\    local args = task.resume_args
            \\    local n = task.resume_n
            \\    task.resume_args = nil
            \\    task.resume_n = 0
            \\    local function handle(ok, ...)
            \\      if not ok then
            \\        local err = ...
            \\        if task == root_task then
            \\          finish_lua(task, false, error_text(err), err)
            \\        else
            \\          co_close(task.co)
            \\          finish_lua(task, false, error_text(err), nil)
            \\        end
            \\        return
            \\      end
            \\      if status(task.co) == "dead" then
            \\        if task == root_task then
            \\          local count = select("#", ...)
            \\          finish_lua(task, true, { n = count, ... }, nil)
            \\        else
            \\          local child_ok, child_val = ...
            \\          if child_ok then
            \\            finish_lua(task, true, child_val, nil)
            \\          else
            \\            finish_lua(task, false, error_text(child_val), nil)
            \\          end
            \\        end
            \\        return
            \\      end
            \\      local a, b, c, d = ...
            \\      if a == tool_tag and type(b) == "string" and type(c) == "string" then
            \\        submit_pool(task, { 0, 0, b, c })
            \\      elseif a == sleep_tag and type(b) == "number" and b == b and b >= 0 and b <= max_sleep_seconds then
            \\        submit_pool(task, { 0, 1, b })
            \\      elseif a == model_tag and type(b) == "table" then
            \\        submit_pool(task, { 0, 2, b })
            \\      elseif a == transcribe_tag and type(b) == "table" then
            \\        submit_pool(task, { 0, 5, b })
            \\      elseif a == classify_tag and type(b) == "table" then
            \\        submit_pool(task, { 0, 6, b })
            \\      elseif a == watch_tag and type(b) == "number" then
            \\        submit_pool(task, { 0, 3, b })
            \\      elseif a == dialog_tag and type(b) == "number" then
            \\        submit_pool(task, { 0, 4, b })
            \\      elseif a == op_tag then
            \\        if b == "start" then
            \\          if live_tasks >= max_live_tasks then
            \\            task.resume_args = { false, "jig.async.start: too many live tasks" }
            \\            task.resume_n = 2
            \\            enqueue(task)
            \\          else
            \\            local child = make_task(c, task)
            \\            live_tasks = live_tasks + 1
            \\            task.children[child] = true
            \\            task.child_count = task.child_count + 1
            \\            enqueue(child)
            \\            task.resume_args = { true, child.handle }
            \\            task.resume_n = 2
            \\            enqueue(task)
            \\          end
            \\        elseif b == "wait" then
            \\          if task.canceled and task ~= root_task then
            \\            task.resume_args = { false, "canceled" }
            \\            task.resume_n = 2
            \\            enqueue(task)
            \\          elseif c.phase == "done" then
            \\            task.resume_args = { true, c.handle }
            \\            task.resume_n = 2
            \\            enqueue(task)
            \\          else
            \\            task.phase = "awaiting"
            \\            task.awaiting = { targets = { c }, ignore_cancel = false }
            \\            waiting_tasks[task] = true
            \\          end
            \\        elseif b == "close" then
            \\          if c.phase == "done" then
            \\            task.resume_args = { true, c.handle }
            \\            task.resume_n = 2
            \\            enqueue(task)
            \\          else
            \\            task.phase = "awaiting"
            \\            task.awaiting = { targets = { c }, ignore_cancel = d }
            \\            waiting_tasks[task] = true
            \\          end
            \\        elseif b == "waitany" then
            \\          if task.canceled and task ~= root_task then
            \\            task.resume_args = { false, "canceled" }
            \\            task.resume_n = 2
            \\            enqueue(task)
            \\          else
            \\            local found = nil
            \\            for i = 1, #c do
            \\              if c[i].phase == "done" then
            \\                found = c[i].handle
            \\                break
            \\              end
            \\            end
            \\            if found then
            \\              task.resume_args = { true, found }
            \\              task.resume_n = 2
            \\              enqueue(task)
            \\            else
            \\              task.phase = "awaiting"
            \\              task.awaiting = { targets = c, ignore_cancel = false }
            \\              waiting_tasks[task] = true
            \\            end
            \\          end
            \\        else
            \\          if task == root_task then
            \\            finish_lua(task, false, "cannot yield from top-level script",
            \\              "cannot yield from top-level script")
            \\          else
            \\            co_close(task.co)
            \\            finish_lua(task, false, "cannot yield inside jig.async", nil)
            \\          end
            \\        end
            \\      else
            \\        if task == root_task then
            \\          finish_lua(task, false, "cannot yield from top-level script",
            \\            "cannot yield from top-level script")
            \\        else
            \\          co_close(task.co)
            \\          finish_lua(task, false, "cannot yield inside jig.async", nil)
            \\        end
            \\      end
            \\    end
            \\    if n > 0 then
            \\      handle(resume(task.co, unpack(args, 1, n)))
            \\    else
            \\      handle(resume(task.co))
            \\    end
            \\  end
            \\
            \\  root_task = make_task(script_fn, nil)
            \\  enqueue(root_task)
            \\  while true do
            \\    while ready_head <= ready_tail do
            \\      local task = ready[ready_head]
            \\      ready[ready_head] = nil
            \\      ready_head = ready_head + 1
            \\      resume_one(task)
            \\    end
            \\    ready_head, ready_tail = 1, 0
            \\    local to_send = {}
            \\    for i = 1, #submit do
            \\      local entry = submit[i]
            \\      local tok = entry[1]
            \\      local t = waiting_pool[tok]
            \\      if t and t.canceled then
            \\        waiting_pool[tok] = nil
            \\        inflight = inflight - 1
            \\        t.token = nil
            \\        t.resume_args = { cancel_tag }
            \\        t.resume_n = 1
            \\        enqueue(t)
            \\      elseif t then
            \\        to_send[#to_send + 1] = entry
            \\      end
            \\    end
            \\    submit = {}
            \\    if ready_head <= ready_tail then
            \\      if #to_send > 0 then
            \\        for i = 1, #to_send do submit[#submit + 1] = to_send[i] end
            \\      end
            \\    else
            \\      if inflight == 0 then break end
            \\      local replies = step_pool(to_send)
            \\      for k = 1, #replies do
            \\        local reply = replies[k]
            \\        local token = reply[1]
            \\        local task = waiting_pool[token]
            \\        if task then
            \\          waiting_pool[token] = nil
            \\          inflight = inflight - 1
            \\          task.token = nil
            \\          if task.canceled and task ~= root_task then
            \\            task.resume_args = { cancel_tag }
            \\            task.resume_n = 1
            \\            enqueue(task)
            \\          else
            \\            local nargs = reply[2]
            \\            local args = {}
            \\            for j = 1, nargs do args[j] = reply[j + 2] end
            \\            task.resume_args = args
            \\            task.resume_n = nargs
            \\            enqueue(task)
            \\          end
            \\        end
            \\      end
            \\    end
            \\  end
            \\  if root_task.phase ~= "done" then
            \\    for task in pairs(all_tasks) do
            \\      if task ~= root_task and task.phase ~= "done" then
            \\        managed[task.co] = nil
            \\        co_close(task.co)
            \\        task.phase = "done"
            \\      end
            \\    end
            \\    managed[root_task.co] = nil
            \\    co_close(root_task.co)
            \\    error("deadlock: all tasks are waiting on each other", 0)
            \\  end
            \\  if root_task.ok then
            \\    return unpack(root_task.results, 1, root_task.results.n)
            \\  end
            \\  set_err_thread(root_task.co)
            \\  error(root_task.raw_err ~= nil and root_task.raw_err or root_task.err, 0)
            \\end
            \\
            \\return async_tbl, task_cancel, task_close, run_root, managed
        ;
        if (lua.c.luaL_loadbufferx(state, async_src, async_src.len, "=jig", "t") != lua.c.LUA_OK) {
            _ = lua.c.lua_error(state);
        }
        lua.c.lua_pushlightuserdata(state, &tool_call_tag);
        lua.c.lua_pushlightuserdata(state, &sleep_call_tag);
        lua.c.lua_pushlightuserdata(state, &model_call_tag);
        lua.c.lua_pushlightuserdata(state, &transcribe_call_tag);
        lua.c.lua_pushlightuserdata(state, &classify_call_tag);
        lua.c.lua_pushlightuserdata(state, &watch_call_tag);
        lua.c.lua_pushlightuserdata(state, &dialog_wait_tag);
        lua.c.lua_pushlightuserdata(state, &async_op_tag);
        lua.c.lua_pushlightuserdata(state, &pool_canceled_tag);
        lua.c.lua_pushcclosure(state, luaBatchCall, 0);
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaCancelPool, 1);
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaSetErrorThread, 1);
        lua.c.lua_callk(state, 12, 5, 0, null);
        self.managed_ref = lua.c.luaL_ref(state, lua.c.LUA_REGISTRYINDEX);
        self.run_root_ref = lua.c.luaL_ref(state, lua.c.LUA_REGISTRYINDEX);
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaTimeSleep, 1);
        lua.c.lua_rotate(state, -3, 1);
        library.installAsyncCombinators(state, "jig.async");
        lua.c.lua_setfield(state, -2, "async");

        lua.c.lua_setglobal(state, "jig");
    }

    fn luaModelsText(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        if (lua.c.lua_isyieldable(state) == 0) {
            return lua.raise(state, "jig.models.text cannot run inside a C callback such as table.sort", .{});
        }
        const self = fromUpvalue(state);
        if (!self.isManagedThread(state)) {
            return lua.raise(state, "jig.models.text: cannot wait here", .{});
        }
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        _ = library.parseModelTextRequest(state, 1, self.scratch.allocator());
        lua.c.lua_settop(state, 1);
        lua.c.lua_pushlightuserdata(state, &model_call_tag);
        lua.c.lua_rotate(state, 1, 1);
        return lua.c.lua_yieldk(state, 2, 0, afterModelYield);
    }

    fn luaModelsTranscribe(raw: ?lua.State) callconv(.c) c_int {
        const state = raw orelse return 0;
        if (lua.c.lua_isyieldable(state) == 0) {
            return lua.raise(state, "jig.models.transcribe cannot run inside a C callback such as table.sort", .{});
        }
        const self = fromUpvalue(state);
        if (!self.isManagedThread(state)) {
            return lua.raise(state, "jig.models.transcribe: cannot wait here", .{});
        }
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        _ = library.parseModelTranscribeRequest(state, 1, self.scratch.allocator());
        lua.c.lua_settop(state, 1);
        lua.c.lua_pushlightuserdata(state, &transcribe_call_tag);
        lua.c.lua_rotate(state, 1, 1);
        return lua.c.lua_yieldk(state, 2, 0, afterModelYield);
    }

    fn luaModelsClassify(raw: ?lua.State) callconv(.c) c_int {
        const state = raw orelse return 0;
        if (lua.c.lua_isyieldable(state) == 0) {
            return lua.raise(state, "jig.models.classify cannot run inside a C callback such as table.sort", .{});
        }
        const self = fromUpvalue(state);
        if (!self.isManagedThread(state)) {
            return lua.raise(state, "jig.models.classify: cannot wait here", .{});
        }
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        _ = library.parseModelClassifyRequest(state, 1, self.scratch.allocator());
        lua.c.lua_settop(state, 1);
        lua.c.lua_pushlightuserdata(state, &classify_call_tag);
        lua.c.lua_rotate(state, 1, 1);
        return lua.c.lua_yieldk(state, 2, 0, afterModelYield);
    }

    fn afterModelYield(raw: ?lua.State, _: c_int, _: lua.c.lua_KContext) callconv(.c) c_int {
        const state = raw orelse return 0;
        if (lua.c.lua_gettop(state) >= 1 and lua.c.lua_type(state, -1) == lua.c.LUA_TLIGHTUSERDATA and
            lua.c.lua_touserdata(state, -1) == @as(*anyopaque, &pool_canceled_tag))
        {
            return lua.raise(state, "canceled", .{});
        }
        return 2;
    }

    fn luaModelsList(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        const rt = self.ctx.runtime orelse {
            lua.createArray(state, 0);
            return 1;
        };
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const items = rt.modelList(self.scratch.allocator()) catch return lua.outOfMemory(state);
        library.pushModelList(state, items);
        return 1;
    }

    fn installUiTable(state: lua.State, self: *Runner) void {
        lua.c.lua_createtable(state, 0, 0);
        self.open_dialogs_ref = lua.c.luaL_ref(state, lua.c.LUA_REGISTRYINDEX);

        _ = lua.c.luaL_newmetatable(state, lua_ui.dialog_meta);
        lua.c.lua_createtable(state, 0, 2);
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaDialogClose, 1);
        lua.c.lua_setfield(state, -2, "close");

        const wait_src =
            \\local check_open, wait_tag, cancel_tag = ...
            \\local yield, error = coroutine.yield, error
            \\return function(self)
            \\  local id = check_open(self)
            \\  if not id then return nil end
            \\  local ans, fn, ctx = yield(wait_tag, id)
            \\  if ans == cancel_tag then error("canceled", 0) end
            \\  if fn then fn(ctx, ans) end
            \\  return ans
            \\end
        ;
        if (lua.c.luaL_loadbufferx(state, wait_src, wait_src.len, "=jig.ui.dialog", "t") != lua.c.LUA_OK) {
            _ = lua.c.lua_error(state);
        }
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaDialogCheckOpen, 1);
        lua.c.lua_pushlightuserdata(state, &dialog_wait_tag);
        lua.c.lua_pushlightuserdata(state, &pool_canceled_tag);
        lua.c.lua_callk(state, 3, 1, 0, null);
        lua.c.lua_setfield(state, -2, "wait");
        lua.c.lua_setfield(state, -2, "__index");
        lua.c.lua_settop(state, -2);

        lua.c.lua_createtable(state, 0, 2);
        lua.c.lua_createtable(state, 0, 3);
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaSurfacesSet, 1);
        lua.c.lua_setfield(state, -2, "set");
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaSurfacesGet, 1);
        lua.c.lua_setfield(state, -2, "get");
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaSurfacesList, 1);
        lua.c.lua_setfield(state, -2, "list");
        lua.c.lua_setfield(state, -2, "surfaces");

        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaUiDialog, 1);
        lua.c.lua_setfield(state, -2, "dialog");
        lua.c.lua_setfield(state, -2, "ui");
    }

    fn luaSurfacesSet(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        const id = lua_ui.checkSurfaceId(state, 1, "jig.ui.surfaces.set");
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const arena = self.scratch.allocator();
        const spec = lua_ui.readSurfaceSpec(state, arena);
        const rt = self.ctx.runtime orelse lua.raise(state, "jig.ui.surfaces.set: unavailable", .{});
        rt.surfacesSet(id, spec) catch |err| switch (err) {
            error.OutOfMemory => lua.outOfMemory(state),
            else => lua.raise(state, "jig.ui.surfaces.set: {s}", .{@errorName(err)}),
        };
        return 0;
    }

    fn luaSurfacesGet(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        if (lua.c.lua_type(state, 1) != lua.c.LUA_TSTRING) {
            lua.raise(state, "jig.ui.surfaces.get: id must be a string", .{});
        }
        const id = lua.string(state, 1).?;
        const rt = self.ctx.runtime orelse {
            lua.c.lua_pushnil(state);
            return 1;
        };
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const arena = self.scratch.allocator();
        const surf = (rt.surfacesGet(arena, id) catch lua.outOfMemory(state)) orelse {
            lua.c.lua_pushnil(state);
            return 1;
        };
        lua_ui.pushSurface(state, arena, surf);
        return 1;
    }

    fn luaSurfacesList(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        const rt = self.ctx.runtime orelse {
            lua.c.lua_createtable(state, 0, 0);
            return 1;
        };
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const arena = self.scratch.allocator();
        const items = rt.surfacesList(arena) catch lua.outOfMemory(state);
        lua_ui.pushSurfaceList(state, arena, items);
        return 1;
    }

    fn luaUiDialog(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const arena = self.scratch.allocator();
        const spec = lua_ui.readDialogSpec(state, arena);
        const dialog: dialogs.Dialog = .{
            .id = 0,
            .activity = spec.activity,
            .questions = spec.questions,
        };
        const id: u32 = if (self.ctx.runtime) |rt|
            rt.dialogOpen(dialog) catch lua.outOfMemory(state)
        else
            0;

        lua.c.lua_createtable(state, 0, 1);
        lua.c.lua_pushinteger(state, id);
        lua.c.lua_setfield(state, -2, "id");
        _ = lua.c.luaL_getmetatable(state, lua_ui.dialog_meta);
        _ = lua.c.lua_setmetatable(state, -2);
        const handle = lua.c.lua_gettop(state);

        if (id == 0) {
            if (spec.has_fn) {
                lua.c.lua_pushvalue(state, 2);
                pushAgentMetadata(state, self.ctx.env.metadata);
                lua.c.lua_pushnil(state);
                lua.c.lua_callk(state, 2, 0, 0, null);
            }
            lua.c.lua_settop(state, handle);
            return 1;
        }

        self.open_dialog_ids.append(self.backing_gpa, id) catch {
            if (self.ctx.runtime) |rt| rt.dialogClose(id);
            lua.outOfMemory(state);
        };
        _ = lua.c.lua_rawgeti(state, lua.c.LUA_REGISTRYINDEX, self.open_dialogs_ref);
        lua.c.lua_createtable(state, 0, 2);
        lua.c.lua_pushvalue(state, 3);
        lua.c.lua_setfield(state, -2, "items");
        if (spec.has_fn) {
            lua.c.lua_pushvalue(state, 2);
            lua.c.lua_setfield(state, -2, "fn");
        }
        lua.c.lua_rawseti(state, -2, id);
        lua.c.lua_settop(state, handle);
        return 1;
    }

    fn luaDialogClose(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        const id = lua_ui.handleId(state, 1);
        if (id == 0) return 0;
        _ = lua.c.lua_rawgeti(state, lua.c.LUA_REGISTRYINDEX, self.open_dialogs_ref);
        lua.c.lua_pushnil(state);
        lua.c.lua_rawseti(state, -2, id);
        lua.c.lua_settop(state, -2);
        self.removeOpenDialogId(id);
        if (self.ctx.runtime) |rt| rt.dialogClose(id);
        return 0;
    }

    fn luaDialogCheckOpen(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        if (lua.c.lua_isyieldable(state) == 0 or !self.isManagedThread(state)) {
            return lua.raise(state, "dialog:wait: cannot wait here", .{});
        }
        const id = lua_ui.handleId(state, 1);
        if (id == 0 or !self.hasOpenDialogId(id)) {
            lua.c.lua_pushnil(state);
            return 1;
        }
        _ = lua.c.lua_rawgeti(state, lua.c.LUA_REGISTRYINDEX, self.open_dialogs_ref);
        const kind = lua.c.lua_rawgeti(state, -1, id);
        lua.c.lua_settop(state, -3);
        if (kind != lua.c.LUA_TTABLE) {
            lua.c.lua_pushnil(state);
            return 1;
        }
        lua.c.lua_pushinteger(state, id);
        return 1;
    }

    fn pushAgentMetadata(state: lua.State, meta: tools.Context.Metadata) void {
        const name: ?[]const u8 = if (meta.agent) |def|
            def.name
        else if (meta.agent_id != null)
            "default"
        else
            null;
        lua.push(state, .{
            .id = meta.agent_id,
            .session = meta.session,
            .parent = meta.parent,
            .name = name,
            .model = meta.model,
            .thinking = meta.thinking,
            .cwd = meta.cwd,
        });
    }

    fn luaAgentsList(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        const rt = self.ctx.runtime orelse {
            lua.createArray(state, 0);
            return 1;
        };
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const items = rt.agentsList(self.scratch.allocator()) catch return lua.outOfMemory(state);
        lua.createArray(state, items.len);
        for (items, 1..) |agent, idx| {
            lua.push(state, .{
                .id = agent.id,
                .parent = agent.parent,
                .name = agent.name,
                .title = agent.title,
                .state = agent.state,
                .model = agent.model,
                .thinking = agent.thinking,
                .cwd = agent.cwd,
                .running_jobs = agent.running_jobs,
            });
            lua.c.lua_rawseti(state, -2, @intCast(idx));
        }
        return 1;
    }

    fn luaAgentsDefinitions(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        const rt = self.ctx.runtime orelse {
            lua.createArray(state, 0);
            return 1;
        };
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const items = rt.agentsDefs(self.scratch.allocator()) catch
            return lua.outOfMemory(state);
        lua.createArray(state, items.len);
        for (items, 1..) |def, idx| {
            lua.push(state, .{
                .name = def.name,
                .description = def.description,
                .model = def.model,
                .thinking = def.thinking,
                .tools = if (def.tools) |names|
                    lua.dottedToolNames(self.scratch.allocator(), names) catch lua.outOfMemory(state)
                else
                    null,
            });
            lua.c.lua_rawseti(state, -2, @intCast(idx));
        }
        return 1;
    }

    fn pushMissingAgent(state: lua.State, arena: Allocator, agent: ?[]const u8) c_int {
        lua.c.lua_pushnil(state);
        if (agent) |id| {
            if (id.len > 0) {
                const msg = arena.print("unknown agent {s}", .{id}) catch return lua.outOfMemory(state);
                lua.pushString(state, msg);
                return 2;
            }
        }
        lua.pushString(state, "unknown agent");
        return 2;
    }

    fn luaJobsList(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const arena = self.scratch.allocator();
        const opts = library.parseJobsListOptions(state, "jig.jobs.list", arena);
        const rt = self.ctx.runtime orelse {
            lua.c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        };
        if (!rt.hasJobsApi()) {
            lua.c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        }
        const target = opts.agent orelse self.ctx.env.metadata.agent_id;
        const listed = (rt.listJobs(arena, target, opts.include_children) catch return lua.outOfMemory(state)) orelse {
            return pushMissingAgent(state, arena, target);
        };
        lua.createArray(state, listed.len);
        for (listed, 1..) |summary, idx| {
            library.pushJobInfo(state, arena, summary, null);
            lua.c.lua_rawseti(state, -2, @intCast(idx));
        }
        return 1;
    }

    fn luaJobsGet(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        var is_int: c_int = 0;
        const id = lua.c.lua_tointegerx(state, 1, &is_int);
        if (is_int == 0) lua.raise(state, "jig.jobs.get: id must be an integer", .{});
        const rt = self.ctx.runtime orelse {
            lua.c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        };
        if (!rt.hasJobsApi()) {
            lua.c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        }
        if (id < 1 or id > std.math.maxInt(u32)) {
            lua.c.lua_pushnil(state);
            return 1;
        }
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const arena = self.scratch.allocator();
        const found = (rt.getJob(arena, @intCast(id)) catch return lua.outOfMemory(state)) orelse {
            lua.c.lua_pushnil(state);
            return 1;
        };
        library.pushJobInfo(state, arena, found.summary, found.output);
        return 1;
    }

    fn luaHistory(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const scratch_alloc = self.scratch.allocator();
        const opts = library.parseHistoryOptions(state, scratch_alloc, "jig.history");
        const rt = self.ctx.runtime orelse {
            lua.c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        };
        const has_api = if (opts.include_children) rt.hasReadSubtreeHistory() else rt.hasReadHistory();
        if (!has_api) {
            lua.c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        }
        const target = opts.agent orelse self.ctx.env.metadata.agent_id orelse {
            lua.c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        };
        const at_id: ?u32 = if (opts.at) |at_raw|
            std.fmt.parseInt(u32, at_raw, 10) catch {
                lua.createArray(state, 0);
                lua.c.lua_pushinteger(state, 0);
                return 2;
            }
        else
            null;

        const query = library.historyQuery(scratch_alloc, opts, at_id, true) catch return lua.outOfMemory(state);
        const found = (if (opts.include_children)
            rt.readSubtreeHistory(scratch_alloc, target, query, self.ctx.call.abort)
        else
            rt.readHistory(scratch_alloc, target, query)) catch |err| switch (err) {
            error.OutOfMemory => return lua.outOfMemory(state),
            error.ReadFailed => return lua.raise(state, "jig.history: cannot read session history", .{}),
            error.Canceled => return lua.raise(state, "jig.history: canceled", .{}),
        };
        const page = found orelse return pushMissingAgent(state, scratch_alloc, target);
        library.pushHistoryPage(state, scratch_alloc, page);
        return 2;
    }

    fn luaUsage(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const arena = self.scratch.allocator();
        const opts = library.parseUsageOptions(state, "jig.usage", arena);
        const rt = self.ctx.runtime orelse {
            lua.c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        };
        if (!rt.hasFillUsage()) {
            lua.c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        }
        const target = opts.agent orelse self.ctx.env.metadata.agent_id;
        var status: ui_status.Status = .{ .model = "", .cwd = "" };
        const found = rt.fillUsage(arena, target, &status, !opts.include_children) catch
            return lua.outOfMemory(state);
        if (!found) return pushMissingAgent(state, arena, target);
        library.pushUsage(state, status);
        return 1;
    }

    fn runModelText(
        self: *Runner,
        call_arena: Allocator,
        raw_req: provider.ChatRequest,
    ) Allocator.Error!provider.ChatOutcome {
        const rt = self.ctx.runtime orelse return .{ .err = "model calls are not available here" };
        if (!rt.hasModelText()) return .{ .err = "model calls are not available here" };
        if (self.model_calls_made >= self.limits.model_calls) {
            const msg = try call_arena.print(
                "model call limit reached ({d} calls per script)",
                .{self.limits.model_calls},
            );
            return .{ .err = msg };
        }
        self.model_calls_made += 1;
        var req = raw_req;
        req.agent = self.ctx.env.metadata.agent_id;
        req.abort = self.ctx.call.abort;
        req.cancel = null;
        return rt.modelText(call_arena, req);
    }

    /// Counts one model call. Returns a message when the script made too many.
    fn countModelCall(self: *Runner, call_arena: Allocator) Allocator.Error!?[]const u8 {
        if (self.model_calls_made >= self.limits.model_calls) return try call_arena.print(
            "model call limit reached ({d} calls per script)",
            .{self.limits.model_calls},
        );
        self.model_calls_made += 1;
        return null;
    }

    fn classify(
        self: *Runner,
        call_arena: Allocator,
        query: provider.ClassifyRequest.Query,
        abort: *const Latch,
    ) provider.ClassifyOutcome {
        const rt = self.ctx.runtime orelse return .{ .err = "classification is not available here" };
        return rt.modelClassify(call_arena, .{
            .query = query,
            .agent = self.ctx.env.metadata.agent_id,
            .abort = abort,
        });
    }

    fn runModelTranscribe(
        self: *Runner,
        call_arena: Allocator,
        raw_req: provider.TranscribeRequest,
    ) Allocator.Error!provider.TranscribeOutcome {
        const rt = self.ctx.runtime orelse return .{ .err = "transcription is not available here" };
        if (!rt.hasModelTranscribe()) return .{ .err = "transcription is not available here" };
        if (self.model_calls_made >= self.limits.model_calls) {
            const msg = try call_arena.print(
                "model call limit reached ({d} calls per script)",
                .{self.limits.model_calls},
            );
            return .{ .err = msg };
        }
        self.model_calls_made += 1;
        var req = raw_req;
        req.abort = self.ctx.call.abort;
        req.cancel = null;
        return rt.modelTranscribe(call_arena, req);
    }

    fn luaTimeSleep(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const seconds = library.parseSleepSeconds(state);
        if (lua.c.lua_isyieldable(state) == 0) {
            return lua.raise(state, "jig.time.sleep cannot run inside a C callback such as table.sort", .{});
        }
        const self = fromUpvalue(state);
        if (!self.isManagedThread(state)) {
            return lua.raise(state, "jig.time.sleep: cannot wait here", .{});
        }
        lua.c.lua_settop(state, 0);
        lua.c.lua_pushlightuserdata(state, &sleep_call_tag);
        lua.c.lua_pushnumber(state, seconds);
        return lua.c.lua_yieldk(state, 2, 0, afterSleepYield);
    }

    fn afterSleepYield(raw: ?lua.State, _: c_int, _: lua.c.lua_KContext) callconv(.c) c_int {
        const state = raw orelse return 0;
        if (lua.c.lua_gettop(state) >= 1 and lua.c.lua_type(state, -1) == lua.c.LUA_TLIGHTUSERDATA and
            lua.c.lua_touserdata(state, -1) == @as(*anyopaque, &pool_canceled_tag))
        {
            return lua.raise(state, "canceled", .{});
        }
        return 1;
    }

    fn luaProgress(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self: *Runner = @ptrCast(@alignCast(lua.c.lua_touserdata(state, lua.c.lua_upvalueindex(1))));
        const text: []const u8 = switch (lua.c.lua_type(state, 1)) {
            lua.c.LUA_TNIL, lua.c.LUA_TNONE => "",
            lua.c.LUA_TSTRING => lua.string(state, 1).?,
            else => return lua.raise(state, "jig.progress: text must be a string or nil", .{}),
        };
        self.ctx.setProgress(definition.name, text);
        return 0;
    }

    fn luaPost(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const call_arena = self.scratch.allocator();
        const own: ?[]const u8 = if (self.ctx.env.metadata.agent_id) |id|
            if (id.len > 0) id else null
        else
            null;
        const post = library.parsePost(state, "jig.post", call_arena, own, .{
            .max_text_bytes = self.limits.output_bytes,
            .max_data_bytes = self.limits.output_bytes,
        });
        if (post.delivery == .interrupt) {
            const self_targeted = if (own) |id| blk: {
                for (post.to) |target| if (protocol.matchesAgentId(id, target)) break :blk true;
                break :blk false;
            } else post.to.len == 0;
            if (self_targeted) lua.raise(state, "jig.post: a script may not interrupt its own agent", .{});
        }
        if (self.calls_made >= self.limits.calls) {
            const msg = call_arena.print(
                "tool call limit reached ({d} calls per script)",
                .{self.limits.calls},
            ) catch "tool call limit reached";
            lua.c.lua_pushnil(state);
            lua.pushString(state, msg);
            return 2;
        }
        const rt = self.ctx.runtime orelse {
            lua.c.lua_pushnil(state);
            lua.pushString(state, "runtime unavailable");
            return 2;
        };
        if (!rt.hasSend()) {
            lua.c.lua_pushnil(state);
            lua.pushString(state, "unavailable");
            return 2;
        }
        self.calls_made += 1;
        return library.pushPostResult(state, rt.send(call_arena, &post));
    }

    fn luaCancelPool(raw: ?lua.State) callconv(.c) c_int {
        const state = raw orelse return 0;
        const self = fromUpvalue(state);
        var is_int: c_int = 0;
        const token = lua.c.lua_tointegerx(state, 1, &is_int);
        if (is_int == 0 or token < 1 or token > std.math.maxInt(u32)) return 0;
        if (self.pool) |pool| pool.cancelToken(@intCast(token));
        return 0;
    }

    fn luaSetErrorThread(raw: ?lua.State) callconv(.c) c_int {
        const state = raw orelse return 0;
        const self = fromUpvalue(state);
        const co = lua.c.lua_tothread(state, 1) orelse return 0;
        if (self.error_thread_ref != lua.c.LUA_NOREF) {
            lua.c.luaL_unref(state, lua.c.LUA_REGISTRYINDEX, self.error_thread_ref);
        }
        lua.c.lua_pushvalue(state, 1);
        self.error_thread_ref = lua.c.luaL_ref(state, lua.c.LUA_REGISTRYINDEX);
        self.error_thread = co;
        return 0;
    }

    fn luaBatchCall(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        if (lua.c.lua_isyieldable(state) == 0) {
            return lua.raise(state, "tool calls cannot run inside a C callback such as table.sort", .{});
        }
        lua.c.luaL_checktype(state, 1, lua.c.LUA_TTABLE);
        lua.c.lua_settop(state, 1);
        lua.c.lua_pushlightuserdata(state, &batch_call_tag);
        lua.c.lua_insert(state, 1);
        return lua.c.lua_yieldk(state, 2, 0, afterBatchYield);
    }

    fn afterBatchYield(raw: ?lua.State, _: c_int, _: lua.c.lua_KContext) callconv(.c) c_int {
        return lua.c.lua_gettop(raw.?);
    }

    fn fromUpvalue(state: lua.State) *Runner {
        return @ptrCast(@alignCast(lua.c.lua_touserdata(state, lua.c.lua_upvalueindex(1)).?));
    }

    fn wrapStringPatterns(state: lua.State, self: *Runner) void {
        if (lua.c.lua_getglobal(state, "string") != lua.c.LUA_TTABLE) {
            lua.c.lua_pop(state, 1);
            return;
        }
        const entries = .{
            .{ "find", true },
            .{ "match", false },
            .{ "gmatch", false },
            .{ "gsub", false },
        };
        inline for (entries) |entry| {
            if (lua.c.lua_getfield(state, -1, entry[0]) == lua.c.LUA_TFUNCTION) {
                lua.c.lua_pushlightuserdata(state, self);
                lua.c.lua_pushvalue(state, -2);
                lua.c.lua_pushboolean(state, if (entry[1]) 1 else 0);
                lua.c.lua_pushcclosure(state, luaGuardedPattern, 3);
                lua.c.lua_setfield(state, -3, entry[0]);
            }
            lua.c.lua_pop(state, 1);
        }
        lua.c.lua_pop(state, 1);
    }

    fn luaGuardedPattern(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        if (self.ctx.call.abort.isSet()) return lua.raise(state, "interrupted", .{});
        if (self.vm.deadline) |limit| {
            if (std.Io.Timestamp.now(self.ctx.env.io, .awake).compare(.gte, limit)) {
                return lua.raise(state, "stopped: time limit", .{});
            }
        }
        const is_find = lua.c.lua_toboolean(state, lua.c.lua_upvalueindex(3)) != 0;
        const plain = is_find and lua.c.lua_gettop(state) >= 4 and lua.c.lua_toboolean(state, 4) != 0;
        if (!plain and lua.c.lua_gettop(state) >= 2 and lua.c.lua_type(state, 2) == lua.c.LUA_TSTRING) {
            const pattern = lua.string(state, 2).?;
            if (checkPattern(pattern)) |problem| {
                return lua.raise(state, "{s}", .{problem});
            }
        }
        const argc = lua.c.lua_gettop(state);
        lua.c.lua_pushvalue(state, lua.c.lua_upvalueindex(2));
        lua.c.lua_insert(state, 1);
        lua.c.lua_callk(state, argc, lua.c.LUA_MULTRET, 0, null);
        return lua.c.lua_gettop(state);
    }

    fn checkPattern(pattern: []const u8) ?[]const u8 {
        if (pattern.len > max_pattern_bytes) return "pattern too long (max 1024 bytes)";
        var repeats: usize = 0;
        var optionals: usize = 0;
        var wildcards: usize = 0;
        var i: usize = 0;
        while (i < pattern.len) {
            const ch = pattern[i];
            var is_dot = false;
            if (ch == '%') {
                i += 2;
            } else if (ch == '[') {
                i += 1;
                if (i < pattern.len and pattern[i] == '^') i += 1;
                if (i < pattern.len and pattern[i] == ']') i += 1;
                while (i < pattern.len and pattern[i] != ']') {
                    if (pattern[i] == '%' and i + 1 < pattern.len) {
                        i += 2;
                    } else {
                        i += 1;
                    }
                }
                if (i < pattern.len) i += 1;
            } else {
                is_dot = (ch == '.');
                i += 1;
            }
            if (i < pattern.len) {
                switch (pattern[i]) {
                    '*', '+', '-', '?' => |q| {
                        repeats += 1;
                        if (q == '?') optionals += 1;
                        if (is_dot and q != '?') wildcards += 1;
                        if (repeats > max_pattern_repeats) return "pattern has too many repetitions";
                        if (optionals > max_pattern_optionals) return "pattern has too many optional quantifiers";
                        if (wildcards > max_pattern_wildcards) return "pattern has too many wildcard repetitions";
                        i += 1;
                    },
                    else => {},
                }
            }
        }
        return null;
    }

    fn luaToolCall(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        if (lua.c.lua_isyieldable(state) == 0) {
            return lua.raise(state, "tool calls cannot run inside a C callback such as table.sort", .{});
        }
        const self = fromUpvalue(state);
        self.clearMissingToolLookup();
        if (!self.isManagedThread(state)) {
            return lua.raise(state, "tool calls: cannot wait here", .{});
        }
        switch (lua.c.lua_type(state, 2)) {
            lua.c.LUA_TNONE, lua.c.LUA_TNIL => {},
            lua.c.LUA_TFUNCTION => {
                lua.c.lua_settop(state, 2);
                lua.c.lua_pushvalue(state, lua.c.lua_upvalueindex(3));
                lua.c.lua_pushvalue(state, lua.c.lua_upvalueindex(2));
                lua.c.lua_rotate(state, 1, 2);
                lua.c.lua_callk(state, 3, lua.c.LUA_MULTRET, 0, afterToolYield);
                return lua.c.lua_gettop(state);
            },
            else => return lua.raise(state, "the callback must be a function", .{}),
        }
        const name = lua.string(state, lua.c.lua_upvalueindex(2)) orelse "";
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const args_json = encodeArgs(state, self.scratch.allocator());
        lua.c.lua_settop(state, 0);
        lua.c.lua_pushlightuserdata(state, &tool_call_tag);
        lua.pushString(state, name);
        lua.pushString(state, args_json);
        return lua.c.lua_yieldk(state, 3, 0, afterToolYield);
    }

    fn afterToolYield(raw: ?lua.State, _: c_int, _: lua.c.lua_KContext) callconv(.c) c_int {
        const state = raw orelse return 0;
        const top = lua.c.lua_gettop(state);
        if (top >= 1 and lua.c.lua_type(state, 1) == lua.c.LUA_TLIGHTUSERDATA and
            lua.c.lua_touserdata(state, 1) == @as(*anyopaque, &pool_canceled_tag))
        {
            return lua.raise(state, "canceled", .{});
        }
        return top;
    }

    /// Pushes the Lua function that runs a tool call with a callback.
    fn pushWatchFunction(state: lua.State, self: *Runner) void {
        const source =
            \\local open, next_step, finish, cancel = ...
            \\local pcall, error, setmetatable = pcall, error, setmetatable
            \\return function(name, args, callback)
            \\  local id, problem = open(args, name)
            \\  if not id then return nil, problem end
            \\  local done = false
            \\  local guard <close> = setmetatable({}, {
            \\    __close = function()
            \\      if not done then cancel(id) end
            \\    end,
            \\  })
            \\  while true do
            \\    local ended, value, err = next_step(id)
            \\    if ended then
            \\      done = true
            \\      return value, err
            \\    end
            \\    local ok, answer = pcall(callback, value)
            \\    if ok and answer ~= nil then
            \\      local encoded, reason = pcall(finish, answer, id)
            \\      if not encoded then
            \\        ok, answer = false, reason
            \\      end
            \\    end
            \\    if not ok then
            \\      done = true
            \\      cancel(id)
            \\      error(answer, 0)
            \\    end
            \\  end
            \\end
        ;
        if (lua.c.luaL_loadbufferx(state, source, source.len, "=jig", "t") != lua.c.LUA_OK) {
            _ = lua.c.lua_error(state);
        }
        inline for (.{ luaWatchOpen, luaWatchNext, luaWatchFinish, luaWatchCancel }) |function| {
            lua.c.lua_pushlightuserdata(state, self);
            lua.c.lua_pushcclosure(state, function, 1);
        }
        lua.c.lua_callk(state, 4, 1, 0, null);
    }

    /// `open(args, name)`: starts the call. Returns its id, or nil and the reason.
    fn luaWatchOpen(raw: ?lua.State) callconv(.c) c_int {
        const state = raw orelse return 0;
        const self = fromUpvalue(state);
        const name = lua.string(state, 2) orelse "";
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const scratch = self.scratch.allocator();
        const args_json = encodeArgs(state, scratch);
        const problem = self.watchProblem(scratch, name) catch return lua.raise(state, "out of memory", .{});
        if (problem) |text| {
            pushResult(state, scratch, refusal(self.ctx, scratch, name, text));
            return 2;
        }
        self.calls_made += 1;
        const call_id = self.nextChildId(scratch) catch return lua.raise(state, "out of memory", .{});
        const id = self.calls_made;
        self.openWatch(id, call_id, name, args_json) catch |err|
            return lua.raise(state, "cannot start the tool call: {t}", .{err});
        lua.c.lua_pushinteger(state, id);
        return 1;
    }

    fn openWatch(
        self: *Runner,
        id: u32,
        call_id: []const u8,
        name: []const u8,
        args_json: []const u8,
    ) (Allocator.Error || std.Io.ConcurrentError)!void {
        if (isStaged(self.ctx, name)) {
            _ = try self.staged_calls.open(self.backing_gpa, self.ctx, .{
                .id = id,
                .call_id = call_id,
                .name = name,
                .args_json = args_json,
                .execute = executeStaged,
            });
        } else {
            _ = try self.watched.open(self.backing_gpa, self.ctx, .{
                .id = id,
                .call_id = call_id,
                .name = name,
                .args_json = args_json,
                .execute = executeWatched,
            });
        }
    }

    fn executeStaged(
        request: *const StagedCall.Request,
        ctx: tools.Context,
        arena: Allocator,
    ) Allocator.Error!tools.Result {
        return executeNestedCall(ctx, arena, request.call_id, request.name, request.args_json);
    }

    /// The reason that a call of the tool `name` with a callback cannot start.
    fn watchProblem(self: *Runner, arena: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        if (self.calls_made >= self.limits.calls) {
            return try arena.print("tool call limit reached ({d} calls per script)", .{self.limits.calls});
        }
        const available = if (self.ctx.runtime) |rt| rt.tools else null;
        const tool = if (available) |found| found.registry.find(name) else null;
        if (self.ctx.env.gpa == null or available == null) return "tool calls are not available here";
        if (tool == null) return try arena.print("unknown tool: {s}", .{try protocol.dottedToolName(arena, name)});
        return null;
    }

    fn executeWatched(
        request: *const JsonCall.Request,
        ctx: tools.Context,
        arena: Allocator,
    ) Allocator.Error!tools.Result {
        return executeNestedCall(ctx, arena, request.call_id, request.name, request.args_json);
    }

    /// `next_step(id)`: returns false and a value for the callback, or true
    /// and the result of the call.
    fn luaWatchNext(raw: ?lua.State) callconv(.c) c_int {
        const state = raw orelse return 0;
        const self = fromUpvalue(state);
        if (!self.isManagedThread(state)) {
            return lua.raise(state, "tool calls: cannot wait here", .{});
        }
        const id = lua.c.lua_tointegerx(state, 1, null);
        lua.c.lua_settop(state, 0);
        lua.c.lua_pushlightuserdata(state, &watch_call_tag);
        lua.c.lua_pushinteger(state, id);
        return lua.c.lua_yieldk(state, 2, 0, afterToolYield);
    }

    /// `finish(answer, id)`: ends the call with `answer`.
    fn luaWatchFinish(raw: ?lua.State) callconv(.c) c_int {
        const state = raw orelse return 0;
        const self = fromUpvalue(state);
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const watched = self.watchedAt(state, 2) orelse return lua.raise(state, "the call has ended", .{});
        switch (watched) {
            .json => |call| {
                const json = encodeArgs(state, self.scratch.allocator());
                call.finish(json) catch return lua.raise(state, "out of memory", .{});
            },
            .staged => |call| {
                const path: lua.Path = .{ .setting = "the callback's result" };
                const reply = lua.read(state, lua_result.Result, self.scratch.allocator(), 1, path).result;
                call.finish(reply) catch return lua.raise(state, "out of memory", .{});
            },
        }
        return 0;
    }

    fn luaWatchCancel(raw: ?lua.State) callconv(.c) c_int {
        const state = raw orelse return 0;
        if (fromUpvalue(state).watchedAt(state, 1)) |watched| watched.cancel();
        return 0;
    }

    fn watchedAt(self: *const Runner, state: lua.State, index: c_int) ?Watch {
        var is_int: c_int = 0;
        const id = lua.c.lua_tointegerx(state, index, &is_int);
        if (is_int == 0) return null;
        const number = std.math.cast(u32, id) orelse return null;
        if (self.watched.find(number)) |call| return .{ .json = call };
        if (self.staged_calls.find(number)) |call| return .{ .staged = call };
        return null;
    }

    fn encodeArgs(state: lua.State, arena: Allocator) []const u8 {
        if (lua.c.lua_gettop(state) < 1 or lua.c.lua_type(state, 1) == lua.c.LUA_TNIL) return "{}";
        var buffer: std.Io.Writer.Allocating = .init(arena);
        var encoder: lua.Encoder = .init(&buffer.writer);
        encoder.write(state, 1) catch |err| switch (err) {
            error.WriteFailed => lua.raise(state, "out of memory", .{}),
            error.Unsupported => lua.raise(state, "{s}", .{encoder.problem}),
        };
        return buffer.written();
    }

    fn nextChildId(self: *Runner, alloc: Allocator) Allocator.Error![]const u8 {
        const seq: u32 = if (self.ctx.call.nested_seq) |counter|
            counter.fetchAdd(1, .acq_rel) + 1
        else blk: {
            self.call_seq += 1;
            break :blk self.call_seq;
        };
        return if (self.ctx.call.call_id.len > 0)
            alloc.print("{s}/{d}", .{ self.ctx.call.call_id, seq })
        else
            alloc.print("{d}", .{seq});
    }

    fn runToolCall(
        self: *Runner,
        call_arena: Allocator,
        name: []const u8,
        args_json: []const u8,
    ) Allocator.Error!tools.Result {
        if (self.calls_made >= self.limits.calls) {
            return refusal(
                self.ctx,
                call_arena,
                name,
                try call_arena.print("tool call limit reached ({d} calls per script)", .{self.limits.calls}),
            );
        }
        self.calls_made += 1;
        const child_id = try self.nextChildId(call_arena);
        var ctx = self.ctx;
        ctx.call.callback = null;
        return executeNestedCall(ctx, call_arena, child_id, name, args_json);
    }

    fn luaPrint(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        const count = lua.c.lua_gettop(state);
        if (lua.c.lua_checkstack(state, count + 8) == 0) {
            return lua.raise(state, "not enough stack space", .{});
        }
        var index: c_int = 1;
        while (index <= count) : (index += 1) {
            const shown = self.binaryText(state, index) catch lua.raise(state, "out of memory", .{});
            if (shown) |text| lua.pushString(state, text) else _ = lua.c.luaL_tolstring(state, index, null);
        }
        var stream: StreamBuffer = .{ .runner = self };
        index = 1;
        while (index <= count) : (index += 1) {
            if (index > 1) {
                self.append(state, "\t");
                stream.write("\t");
            }
            const text = lua.string(state, count + index) orelse "";
            self.append(state, text);
            stream.write(text);
        }
        self.append(state, "\n");
        stream.write("\n");
        stream.flush();
        lua.c.lua_settop(state, count);
        return 0;
    }

    const max_binary_search = 10_000;

    /// The text of a value that is or contains binary data, or null for
    /// another value. Adds its images to the output.
    fn binaryText(self: *Runner, state: lua.State, index: c_int) Allocator.Error!?[]const u8 {
        if (try showBinary(self, state, index)) |shown| return shown;
        if (!self.vm.holds_binary) return null;
        var left: usize = max_binary_search;
        if (!containsBinary(state, index, 0, &left)) return null;
        const out = &self.printed_table;
        out.clearRetainingCapacity();
        var encoder: lua.Encoder = .init(&out.writer);
        encoder.binary = self.binaryForm();
        encoder.write(state, index) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.Unsupported => return null,
        };
        return out.written();
    }

    fn containsBinary(state: lua.State, raw_index: c_int, depth: usize, left: *usize) bool {
        const index = lua.c.lua_absindex(state, raw_index);
        if (lua.c.lua_type(state, index) != lua.c.LUA_TTABLE) {
            return lua.Binary.at(state, index) != null or lua_content.holdsMedia(state, index);
        }
        if (depth == 8 or lua.c.lua_checkstack(state, 6) == 0) return false;
        lua.c.lua_pushnil(state);
        while (lua.c.lua_next(state, index) != 0) {
            if (left.* == 0 or containsBinary(state, -1, depth + 1, left)) {
                lua.c.lua_settop(state, -3);
                return left.* > 0;
            }
            left.* -= 1;
            lua.c.lua_settop(state, -2);
        }
        return false;
    }

    fn binaryForm(self: *Runner) lua.Encoder.BinaryText {
        return .{ .ctx = self, .text = showBinary };
    }

    /// The text of the binary data at `index`, or null for another value. Adds
    /// an image to the output.
    fn showBinary(ctx: *anyopaque, state: lua.State, index: c_int) Allocator.Error!?[]const u8 {
        const self: *Runner = @ptrCast(@alignCast(ctx));
        if (lua_content.Media.at(state, index)) |media| return try self.showImage(media);
        if (lua.c.lua_checkstack(state, 4) != 0 and lua_content.Sequence.pushItems(state, index)) {
            defer lua.c.lua_settop(state, -2);
            return try self.showItems(state);
        }
        const held = lua.Binary.at(state, index) orelse return null;
        if (!std.mem.startsWith(u8, held.media_type, "image/")) return held.describe(&self.binary_text);
        const count = self.images.items.len;
        if (count == content.max_prompt_images) return tools.too_many_images;
        errdefer self.images.shrinkRetainingCapacity(count);
        const text = try tools.imageText(self.arena, held.data, &self.images);
        for (self.images.items[count..]) |*image| image.data = try self.arena.dupe(u8, image.data);
        return text;
    }

    fn showImage(self: *Runner, media: lua_content.Media) Allocator.Error![]const u8 {
        if (self.images.items.len == content.max_prompt_images) return tools.too_many_images;
        const image = try media.image(self.arena);
        return tools.imageText(self.arena, image.data, &self.images);
    }

    /// The text of the list of texts and images on top of the stack.
    fn showItems(self: *Runner, state: lua.State) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var number: lua.c.lua_Integer = 1;
        while (lua.c.lua_rawgeti(state, -1, number) != lua.c.LUA_TNIL) : (number += 1) {
            defer lua.c.lua_settop(state, -2);
            const text = if (lua_content.Media.at(state, -1)) |media|
                try self.showImage(media)
            else
                lua.string(state, -1) orelse continue;
            try out.appendSlice(self.arena, text);
        }
        lua.c.lua_settop(state, -2);
        return out.items;
    }

    /// Puts `binaries` into the value at `index`.
    fn placeBinaries(state: lua.State, raw_index: c_int, binaries: []const tools.Binary) void {
        const index = lua.c.lua_absindex(state, raw_index);
        for (binaries) |binary| {
            const top = lua.c.lua_gettop(state);
            defer lua.c.lua_settop(state, top);
            if (lua.c.lua_checkstack(state, 8) == 0) lua.raise(state, "not enough stack space", .{});
            lua.c.lua_pushvalue(state, index);
            for (binary.path, 1..) |step, position| {
                if (lua.c.lua_type(state, -1) != lua.c.LUA_TTABLE) break;
                switch (step) {
                    .index => |item| lua.c.lua_pushinteger(state, @intCast(item + 1)),
                    .field => |name| lua.pushString(state, name),
                }
                if (position < binary.path.len) {
                    _ = lua.c.lua_rawget(state, -2);
                    lua.c.lua_copy(state, -1, -2);
                    lua.c.lua_settop(state, -2);
                } else {
                    lua.Binary.push(state, .{
                        .media_type = binary.media_type,
                        .data = binary.data,
                    });
                    lua.c.lua_rawset(state, -3);
                }
            }
        }
    }

    fn emitStream(self: *Runner, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.streamed = true;
        self.last_byte_newline = bytes[bytes.len - 1] == '\n';
        if (self.ctx.call.written) |written| {
            // ziglint-ignore: Z026 -- out-of-memory during live output write is reported on return
            written.write(bytes) catch {};
        } else {
            self.ctx.show(bytes);
        }
    }

    const StreamBuffer = struct {
        runner: *Runner,
        buf: [4096]u8 = undefined,
        len: usize = 0,

        fn write(self: *StreamBuffer, bytes: []const u8) void {
            if ((self.runner.ctx.call.output == null and self.runner.ctx.call.written == null) or bytes.len == 0) {
                return;
            }
            if (bytes.len > self.buf.len - self.len) self.flush();
            if (bytes.len >= self.buf.len) {
                self.runner.emitStream(bytes);
                return;
            }
            @memcpy(self.buf[self.len .. self.len + bytes.len], bytes);
            self.len += bytes.len;
        }

        fn flush(self: *StreamBuffer) void {
            if (self.len == 0) return;
            self.runner.emitStream(self.buf[0..self.len]);
            self.len = 0;
        }
    };

    fn findOffered(self: *const Runner, name: []const u8) ?Offered {
        const index = std.sort.binarySearch(Offered, self.offered_tools, name, struct {
            fn cmp(key: []const u8, tool: Offered) std.math.Order {
                return std.mem.order(u8, key, tool.name);
            }
        }.cmp) orelse return null;
        return self.offered_tools[index];
    }

    fn catalogSignature(
        arena: Allocator,
        tool: Offered,
        param_info: ParamInfo,
    ) Allocator.Error![]const u8 {
        if (!tool.target.callback) return param_info.type_text;
        const value_type = if (tool.target.result_json.len == 0)
            "table"
        else
            try formatResultType(arena, tool.target.result_json);
        return arena.print("({s}, callback?: fun(value: {s}): any)", .{ param_info.type_text, value_type });
    }

    fn luaToolsMissingIndex(raw: ?lua.State) callconv(.c) c_int {
        const state = raw orelse return 0;
        const self = fromUpvalue(state);
        const prefix = lua.string(state, lua.c.lua_upvalueindex(2)) orelse "";
        if (lua.c.lua_type(state, 2) == lua.c.LUA_TSTRING) {
            if (lua.string(state, 2)) |key| self.recordMissingToolLookup(prefix, key);
        }
        lua.c.lua_pushnil(state);
        return 1;
    }

    fn setMissingIndexMetatable(self: *Runner, state: lua.State, table_index: c_int, prefix: []const u8) void {
        const abs_index = lua.c.lua_absindex(state, table_index);
        lua.c.lua_createtable(state, 0, 1);
        lua.c.lua_pushlightuserdata(state, self);
        lua.pushString(state, prefix);
        lua.c.lua_pushcclosure(state, luaToolsMissingIndex, 2);
        lua.c.lua_setfield(state, -2, "__index");
        _ = lua.c.lua_setmetatable(state, abs_index);
    }

    fn pushToolsTable(self: *Runner, state: lua.State) void {
        pushWatchFunction(state, self);
        lua.c.lua_createtable(state, 0, @intCast(self.offered_tools.len));
        for (self.offered_tools) |tool| {
            lua.c.lua_pushlightuserdata(state, self);
            lua.pushString(state, tool.target.name);
            lua.c.lua_pushvalue(state, -4);
            lua.c.lua_pushcclosure(state, luaToolCall, 3);
            lua.setTool(state, tool.name);
        }
        const tools_idx = lua.c.lua_absindex(state, -1);
        lua.c.lua_pushnil(state);
        while (lua.c.lua_next(state, tools_idx) != 0) {
            if (lua.c.lua_type(state, -1) == lua.c.LUA_TTABLE and lua.c.lua_type(state, -2) == lua.c.LUA_TSTRING) {
                if (lua.string(state, -2)) |ns| self.setMissingIndexMetatable(state, -1, ns);
            }
            lua.c.lua_pop(state, 1);
        }
        self.setMissingIndexMetatable(state, tools_idx, "");
        lua.c.lua_rotate(state, -2, 1);
        lua.c.lua_settop(state, -2);
    }

    fn luaCatalogRefresh(raw: ?lua.State) callconv(.c) c_int {
        const state = raw orelse return 0;
        const self = fromUpvalue(state);
        if (lua.c.lua_checkstack(state, 8) == 0) return lua.raise(state, "not enough stack space", .{});
        const has_prefix = lua.c.lua_gettop(state) >= 1 and lua.c.lua_type(state, 1) != lua.c.LUA_TNIL;
        const prefix_opt: ?[]const u8 = if (has_prefix) blk: {
            if (lua.c.lua_type(state, 1) != lua.c.LUA_TSTRING) {
                return lua.raise(state, "jig.catalog.refresh expects an optional string prefix", .{});
            }
            const raw_prefix = lua.string(state, 1) orelse
                return lua.raise(state, "jig.catalog.refresh expects an optional string prefix", .{});
            const trimmed = std.mem.trimEnd(u8, raw_prefix, ".");
            break :blk if (trimmed.len > 0) trimmed else null;
        } else null;

        const available = (if (self.ctx.runtime) |rt| rt.tools else null) orelse {
            lua.push(state, .{
                .added = @as(usize, 0),
                .removed = @as(usize, 0),
                .total = self.offered_tools.len,
                .changed = false,
            });
            return 1;
        };
        const dyn = available.registry.dynamic orelse {
            lua.push(state, .{
                .added = @as(usize, 0),
                .removed = @as(usize, 0),
                .total = self.offered_tools.len,
                .changed = false,
            });
            return 1;
        };
        const refresh_fn = dyn.refresh orelse {
            lua.push(state, .{
                .added = @as(usize, 0),
                .removed = @as(usize, 0),
                .total = self.offered_tools.len,
                .changed = false,
            });
            return 1;
        };

        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const scratch_alloc = self.scratch.allocator();
        const result = refresh_fn(dyn.ctx, scratch_alloc, prefix_opt, self.ctx.call.abort) catch |err| {
            if (err == error.OutOfMemory) return lua.outOfMemory(state);
            const msg: []const u8 = switch (err) {
                error.UnknownServer => "unknown MCP server",
                error.NotConnected => "MCP server is not connected; a call to one of its tools connects it",
                error.AuthRequired => "MCP server requires login",
                error.Aborted, error.Canceled => "aborted",
                else => @errorName(err),
            };
            lua.c.lua_pushnil(state);
            lua.pushString(state, msg);
            return 2;
        };

        self.offered_tools = collectOfferedTools(self.arena, self.backing_gpa, self.ctx) catch
            return lua.outOfMemory(state);
        _ = lua.c.lua_getglobal(state, "jig");
        if (lua.c.lua_istable(state, -1)) {
            self.pushToolsTable(state);
            lua.c.lua_setfield(state, -2, "tools");
        }
        lua.c.lua_pop(state, 1);

        lua.push(state, .{
            .added = result.added,
            .removed = result.removed,
            .total = result.total,
            .changed = result.changed,
        });
        return 1;
    }

    fn luaCatalogList(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        if (lua.c.lua_checkstack(state, 6) == 0) return lua.raise(state, "not enough stack space", .{});
        const has_prefix = lua.c.lua_gettop(state) >= 1 and lua.c.lua_type(state, 1) != lua.c.LUA_TNIL;
        const prefix: []const u8 = if (has_prefix) blk: {
            if (lua.c.lua_type(state, 1) != lua.c.LUA_TSTRING) {
                return lua.raise(state, "jig.catalog.list expects an optional string prefix", .{});
            }
            break :blk lua.string(state, 1).?;
        } else "";

        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        lua.createArray(state, 0);
        var out_idx: lua.c.lua_Integer = 0;
        var summary_buf: [max_doc_summary_bytes + 3]u8 = undefined;
        const scratch_alloc = self.scratch.allocator();
        for (self.offered_tools) |tool| {
            if (prefix.len > 0 and !std.mem.startsWith(u8, tool.name, prefix)) continue;
            out_idx += 1;
            const params_json = tool.target.luaParameters(scratch_alloc) catch return lua.outOfMemory(state);
            const param_info = rootParamType(scratch_alloc, params_json) catch ParamInfo{
                .type_text = "table",
                .optional = true,
            };
            const signature = catalogSignature(scratch_alloc, tool, param_info) catch return lua.outOfMemory(state);
            lua.push(state, .{
                .name = tool.name,
                .description = summaryParagraph(tool.target.description, &summary_buf) orelse "",
                .signature = signature,
                .constraints = param_info.constraints,
            });
            lua.c.lua_rawseti(state, -2, out_idx);
        }
        return 1;
    }

    fn luaCatalogDescribe(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        if (lua.c.lua_checkstack(state, 8) == 0) return lua.raise(state, "not enough stack space", .{});
        if (lua.c.lua_gettop(state) < 1 or lua.c.lua_type(state, 1) != lua.c.LUA_TSTRING) {
            return lua.raise(state, "jig.catalog.describe expects a tool name string", .{});
        }
        const name = lua.string(state, 1).?;
        const tool = self.findOffered(name) orelse {
            lua.c.lua_pushnil(state);
            return 1;
        };

        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const scratch_alloc = self.scratch.allocator();

        const def = tool.target.definition(scratch_alloc) catch return lua.outOfMemory(state);
        const params_json = luaParametersJson(def);
        var sig_buf: std.ArrayList(u8) = .empty;
        appendToolSignature(scratch_alloc, tool.name, def, &sig_buf, null) catch return lua.outOfMemory(state);
        const sig = std.mem.trimEnd(u8, sig_buf.items, "\n");
        const params: std.json.Value = if (params_json.len == 0)
            .{ .object = .empty }
        else
            std.json.parseFromSliceLeaky(std.json.Value, scratch_alloc, params_json, .{}) catch |err| switch (err) {
                error.OutOfMemory => return lua.outOfMemory(state),
                else => .{ .object = .empty },
            };

        const result_schema: ?std.json.Value = if (def.result_json.len == 0)
            null
        else
            std.json.parseFromSliceLeaky(std.json.Value, scratch_alloc, def.result_json, .{}) catch |err| switch (err) {
                error.OutOfMemory => return lua.outOfMemory(state),
                else => null,
            };

        lua.push(state, .{
            .name = tool.name,
            .description = tool.target.description,
            .signature = sig,
            .parameters = params,
            .result = result_schema,
        });
        return 1;
    }

    fn luaCatalogSearch(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        if (lua.c.lua_checkstack(state, 8) == 0) return lua.raise(state, "not enough stack space", .{});
        if (lua.c.lua_gettop(state) < 1 or lua.c.lua_type(state, 1) != lua.c.LUA_TSTRING) {
            return lua.raise(state, "jig.catalog.search expects a query string", .{});
        }
        const query = lua.string(state, 1).?;

        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const Options = struct { limit: u64 = default_search_limit, prefix: []const u8 = "" };
        const path: lua.Path = .{ .call = "jig.catalog.search" };
        const options = lua.read(state, ?Options, self.scratch.allocator(), 2, path) orelse Options{};
        if (options.limit == 0) lua.raise(state, "jig.catalog.search: limit must be at least 1", .{});
        const limit = @min(options.limit, max_search_limit);
        const prefix = options.prefix;

        const trimmed = std.mem.trim(u8, query, " \t\r\n");
        var tokens_buf: [max_search_tokens][]const u8 = undefined;
        const tokens = tokenizeQuery(trimmed, &tokens_buf);

        lua.c.lua_createtable(state, 0, 0);
        lua.markArray(state, -1);
        if (tokens.len == 0) return 1;

        const Hit = struct { tool: Offered, score: u32 };
        var hits: [max_search_limit]Hit = undefined;
        var hit_len: usize = 0;
        for (self.offered_tools) |tool| {
            if (prefix.len > 0 and !std.mem.startsWith(u8, tool.name, prefix)) continue;
            const score = scoreTool(tool, trimmed, tokens);
            if (score == 0) continue;
            var pos: usize = hit_len;
            while (pos > 0) : (pos -= 1) {
                const prev = hits[pos - 1];
                const better = score > prev.score or
                    (score == prev.score and std.mem.order(u8, tool.name, prev.tool.name) == .lt);
                if (!better) break;
                if (pos < limit) hits[pos] = prev;
            }
            if (pos < limit) {
                hits[pos] = .{ .tool = tool, .score = score };
                if (hit_len < limit) hit_len += 1;
            }
        }

        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const scratch_alloc = self.scratch.allocator();
        var summary_buf: [max_doc_summary_bytes + 3]u8 = undefined;
        for (hits[0..hit_len], 1..) |hit, idx| {
            const params_json = hit.tool.target.luaParameters(scratch_alloc) catch return lua.outOfMemory(state);
            const param_info = rootParamType(scratch_alloc, params_json) catch ParamInfo{
                .type_text = "table",
                .optional = true,
            };
            const signature = catalogSignature(scratch_alloc, hit.tool, param_info) catch return lua.outOfMemory(state);
            lua.push(state, .{
                .name = hit.tool.name,
                .description = summaryParagraph(hit.tool.target.description, &summary_buf) orelse "",
                .signature = signature,
                .constraints = param_info.constraints,
            });
            lua.c.lua_rawseti(state, -2, @intCast(idx));
        }
        return 1;
    }

    fn append(self: *Runner, state: lua.State, bytes: []const u8) void {
        self.appendBounded(bytes) catch {
            _ = lua.c.lua_pushstring(state, "out of memory");
            _ = lua.c.lua_error(state);
        };
    }

    fn appendBounded(self: *Runner, bytes: []const u8) Allocator.Error!void {
        self.total_bytes += bytes.len;
        if (self.truncated or bytes.len == 0) return;
        if (self.line_capped) {
            self.truncated = true;
            return;
        }

        var slice = bytes;
        if (self.limits.output_lines > 0) {
            var pos: usize = 0;
            while (pos < slice.len) : (pos += 1) {
                if (slice[pos] == '\n') {
                    self.kept_lines += 1;
                    if (self.kept_lines >= self.limits.output_lines) {
                        const end = pos + 1;
                        self.line_capped = true;
                        if (end < slice.len) self.truncated = true;
                        slice = slice[0..end];
                        break;
                    }
                }
            }
        }

        const room = self.limits.output_bytes -| self.output.items.len;
        if (slice.len > room) {
            slice = slice[0..content.cut(slice, room)];
            self.line_capped = false;
            self.truncated = true;
        }
        if (slice.len > 0) try self.output.appendSlice(self.arena, slice);
    }

    fn errorPrefix(self: *Runner) Allocator.Error![]const u8 {
        if (self.total_bytes == 0 and !self.format_truncated) return "";
        return self.finishOutput();
    }

    /// `text` after the output that was shown. Null when nothing shows output.
    fn unshown(self: *const Runner, text: []const u8) Allocator.Error!?[]const u8 {
        if (self.ctx.call.output == null) return null;
        if (text.len == 0 or !self.streamed or self.last_byte_newline) return text;
        return try std.mem.concat(self.arena, u8, &.{ "\n", text });
    }

    fn finishOutput(self: *Runner) Allocator.Error![]const u8 {
        const omitted = self.total_bytes -| self.output.items.len;
        if (!self.truncated and !self.format_truncated and omitted == 0) {
            return if (self.output.items.len == 0) "(no output)" else self.output.items;
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(self.arena, self.output.items);
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(self.arena, '\n');
        if (self.line_capped) {
            try out.print(
                self.arena,
                "[output truncated: kept first {d} lines, {d} bytes omitted]",
                .{ self.limits.output_lines, omitted },
            );
        } else if (self.format_truncated) {
            try out.appendSlice(self.arena, "[output truncated: output limit reached]");
        } else {
            try out.print(self.arena, "[output truncated: {d} bytes omitted]", .{omitted});
        }
        return out.items;
    }
};

fn executeNestedCall(
    ctx: tools.Context,
    arena: Allocator,
    child_id: []const u8,
    name: []const u8,
    args_json: []const u8,
) Allocator.Error!tools.Result {
    const available = (if (ctx.runtime) |rt| rt.tools else null) orelse return tools.plainResult(
        arena,
        "tool calls are not available here",
        true,
    );
    if (available.depth >= max_nesting) {
        return refusal(ctx, arena, name, "not run: tool call nesting limit reached");
    }
    const registered = available.registry.find(name);
    if (registered) |tool| {
        if (!tool.visibility.inLua()) {
            return refusal(ctx, arena, name, "not run: tool is not available in lua");
        }
    }
    const found = available.find(name);
    const render_ctx: tools.RenderContext = .{
        .cwd = ctx.env.metadata.cwd orelse "",
        .session = ctx.env.metadata.session,
        .tools = available,
    };
    const rendered = try available.registry.renderCall(arena, render_ctx, name, args_json);
    const hidden = ctx.call.hidden or rendered == null;
    const emitted = !hidden and ctx.call.nested != null;
    const started: std.Io.Timestamp = .now(ctx.env.io, .awake);
    const started_ms = std.Io.Clock.real.now(ctx.env.io).toMilliseconds();
    const parent_call_id: ?[]const u8 = if (ctx.call.call_id.len > 0) ctx.call.call_id else null;
    if (ctx.call.nested) |nested| {
        nested.on_call(nested.ctx, .{
            .call_id = child_id,
            .parent_call_id = parent_call_id,
            .name = name,
            .args_json = args_json,
            .rendered = if (hidden) null else rendered,
            .hidden = hidden,
            .time = started_ms,
        });
        if (!hidden) nested.on_start(nested.ctx, child_id, started_ms, &.{});
    }

    var child_ctx = ctx;
    child_ctx.call = ctx.call.nestedCall();
    child_ctx.call.script = true;
    const staged_call = if (registered) |tool| tool.stage != null else false;
    child_ctx.call.call_id = if (emitted or staged_call) child_id else ctx.call.call_id;
    child_ctx.call.call_summary = "";
    child_ctx.call.hidden = hidden;
    child_ctx.call.callback = ctx.call.callback;
    child_ctx.call.receivers = ctx.call.receivers;
    child_ctx.call.output = null;
    child_ctx.call.progress = null;
    child_ctx.runtime = child_ctx.runtime.?.withTools(.{
        .registry = available.registry,
        .policy = available.policy,
        .depth = available.depth +| 1,
    });

    var result = if (found == null and registered != null)
        tools.plainResult(arena, "not run: this agent cannot use the tool", true)
    else
        available.registry.call(child_ctx, arena, name, args_json);

    if (result.is_error and isValidationError(result.text)) {
        if (registered) |tool| {
            const param_info = try rootParamType(arena, tool.parameters_json);
            const expected = if (std.mem.eql(u8, param_info.type_text, "table"))
                try arena.print(
                    "{s}\nexpected args: see jig.catalog.describe(\"{s}\").parameters",
                    .{ result.text, try protocol.dottedToolName(arena, name) },
                )
            else
                try arena.print("{s}\nexpected args: {s}", .{ result.text, param_info.type_text });
            result.text = if (param_info.constraints) |constraints|
                try arena.print("{s}\nconstraints: {s}", .{ expected, constraints })
            else
                expected;
            if (result.ended) |*ended| if (ended.* == .completed and ended.completed.outcome == .failure) {
                ended.completed.outcome.failure.content = .{ .text = result.text };
            };
        }
    }
    if (registered) |tool| if (tool.stage != null) {
        result.ended = .of(result);
    };

    const elapsed_ns = started.untilNow(ctx.env.io, .awake).nanoseconds;
    const elapsed_ms: u64 = @intCast(@divTrunc(@max(elapsed_ns, 0), std.time.ns_per_ms));
    const finished_ms = std.Io.Clock.real.now(ctx.env.io).toMilliseconds();
    const journal_details = blk: {
        const details = result.journalDetails();
        if (details.len > 0) break :blk details;
        if (result.is_error and child_ctx.call.abort.isSet()) break :blk tools.killed_aborted_details;
        break :blk "";
    };
    if (ctx.call.nested) |nested| {
        nested.on_result(nested.ctx, .{
            .call_id = child_id,
            .parent_call_id = parent_call_id,
            .hidden = hidden,
            .is_error = result.is_error,
            .summary = if (hidden) &.{} else result.summary,
            .body = result.body,
            .details = journal_details,
            .time = finished_ms,
            .elapsed_ms = elapsed_ms,
        });
    }
    return result;
}

/// The failure of a call of the tool `name` that did not run.
fn refusal(ctx: tools.Context, arena: Allocator, name: []const u8, reason: []const u8) tools.Result {
    var result = tools.plainResult(arena, reason, true);
    if (isStaged(ctx, name)) result.ended = .of(result);
    return result;
}

/// Whether the tool `name` returns shared results.
fn isStaged(ctx: tools.Context, name: []const u8) bool {
    const available = (if (ctx.runtime) |rt| rt.tools else null) orelse return false;
    const tool = available.registry.find(name) orelse return false;
    return tool.stage != null;
}

/// Pushes the result of a call and its error.
fn pushResult(state: lua.State, arena: Allocator, result: tools.Result) void {
    if (result.ended) |ended| {
        std.debug.assert(lua_result.pushEnded(state, arena, ended) == 2);
        return;
    }
    const text = if (result.is_error) result.failure() else result.text;
    if (!result.has_result and !result.is_error) {
        lua.c.lua_pushnil(state);
        lua.c.lua_pushnil(state);
    } else {
        lua.pushToolResult(state, arena, text, result.details_json, result.is_error);
        if (!result.is_error) Runner.placeBinaries(state, -2, result.binaries);
    }
}

/// Pushes the results of `next_step` for `step` and returns how many.
fn pushWatchStep(state: lua.State, arena: Allocator, watch_step: Watch.Step) c_int {
    const step = switch (watch_step) {
        .json => |step| step,
        .staged => |step| return pushStagedStep(state, arena, step),
    };
    switch (step) {
        .value => |json| {
            lua.c.lua_pushboolean(state, 0);
            const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch
                lua.raise(state, "the tool passed a value that is not JSON", .{});
            lua.pushJson(state, value);
            return 2;
        },
        .ended => |result| {
            lua.c.lua_pushboolean(state, 1);
            pushResult(state, arena, result);
            return 3;
        },
        .restarting, .aborted => {
            lua.c.lua_pushboolean(state, 1);
            pushResult(state, arena, .{ .text = "interrupted", .is_error = true });
            return 3;
        },
    }
}

fn pushStagedStep(state: lua.State, arena: Allocator, step: StagedCall.Step) c_int {
    switch (step) {
        .value => |update| {
            lua.c.lua_pushboolean(state, 0);
            lua_result.pushUpdate(state, arena, update);
            return 2;
        },
        .ended => |result| {
            lua.c.lua_pushboolean(state, 1);
            return 1 + lua_result.pushEnded(state, arena, .of(result));
        },
        .restarting, .aborted => {
            lua.c.lua_pushboolean(state, 1);
            return 1 + lua_result.pushEnded(state, arena, .of(.{ .text = "interrupted", .is_error = true }));
        },
    }
}

const PushPoolReplies = struct {
    runner: *Runner,
    thread: lua.State,
    arena: Allocator,
    replies: []const PoolReply,
};

fn pushPoolReplies(vm: *lua.Vm, payload: *PushPoolReplies) void {
    const state = vm.state;
    if (lua.c.lua_checkstack(state, 16) == 0) lua.raise(state, "not enough stack space", .{});
    if (lua.c.lua_checkstack(payload.thread, 1) == 0) lua.raise(state, "not enough stack space", .{});
    lua.c.lua_createtable(state, @intCast(payload.replies.len), 0);
    for (payload.replies, 0..) |reply, index| {
        switch (reply.payload) {
            .tool => |result| {
                lua.c.lua_createtable(state, 4, 0);
                lua.c.lua_pushinteger(state, @intCast(reply.token));
                lua.c.lua_rawseti(state, -2, 1);
                lua.c.lua_pushinteger(state, 2);
                lua.c.lua_rawseti(state, -2, 2);
                pushResult(state, payload.arena, result);
                lua.c.lua_rawseti(state, -3, 4);
                lua.c.lua_rawseti(state, -2, 3);
            },
            .sleep => |ok| {
                lua.c.lua_createtable(state, 3, 0);
                lua.c.lua_pushinteger(state, @intCast(reply.token));
                lua.c.lua_rawseti(state, -2, 1);
                lua.c.lua_pushinteger(state, 1);
                lua.c.lua_rawseti(state, -2, 2);
                lua.c.lua_pushboolean(state, @intFromBool(ok));
                lua.c.lua_rawseti(state, -2, 3);
            },
            .model => |outcome| {
                lua.c.lua_createtable(state, 4, 0);
                lua.c.lua_pushinteger(state, @intCast(reply.token));
                lua.c.lua_rawseti(state, -2, 1);
                lua.c.lua_pushinteger(state, 2);
                lua.c.lua_rawseti(state, -2, 2);
                library.pushChatOutcomePair(state, outcome);
                lua.c.lua_rawseti(state, -3, 4);
                lua.c.lua_rawseti(state, -2, 3);
            },
            .transcribe => |outcome| {
                lua.c.lua_createtable(state, 4, 0);
                lua.c.lua_pushinteger(state, @intCast(reply.token));
                lua.c.lua_rawseti(state, -2, 1);
                lua.c.lua_pushinteger(state, 2);
                lua.c.lua_rawseti(state, -2, 2);
                library.pushTranscribeOutcomePair(state, outcome);
                lua.c.lua_rawseti(state, -3, 4);
                lua.c.lua_rawseti(state, -2, 3);
            },
            .classify => |outcome| {
                lua.c.lua_createtable(state, 4, 0);
                lua.c.lua_pushinteger(state, @intCast(reply.token));
                lua.c.lua_rawseti(state, -2, 1);
                lua.c.lua_pushinteger(state, 2);
                lua.c.lua_rawseti(state, -2, 2);
                library.pushClassifyOutcomePair(state, outcome);
                lua.c.lua_rawseti(state, -3, 4);
                lua.c.lua_rawseti(state, -2, 3);
            },
            .watch => |step| {
                lua.c.lua_createtable(state, 6, 0);
                const table = lua.c.lua_gettop(state);
                lua.c.lua_pushinteger(state, @intCast(reply.token));
                lua.c.lua_rawseti(state, table, 1);
                const count = pushWatchStep(state, payload.arena, step);
                var index_in = count;
                while (index_in > 0) : (index_in -= 1) lua.c.lua_rawseti(state, table, index_in + 2);
                lua.c.lua_pushinteger(state, count);
                lua.c.lua_rawseti(state, table, 2);
            },
            .dialog => |d| {
                lua.c.lua_createtable(state, 5, 0);
                const table = lua.c.lua_gettop(state);
                lua.c.lua_pushinteger(state, @intCast(reply.token));
                lua.c.lua_rawseti(state, table, 1);
                lua.c.lua_pushinteger(state, 3);
                lua.c.lua_rawseti(state, table, 2);
                if (!d.canceled) {
                    payload.runner.removeOpenDialogId(d.id);
                    _ = lua.c.lua_rawgeti(state, lua.c.LUA_REGISTRYINDEX, payload.runner.open_dialogs_ref);
                    const open = lua.c.lua_gettop(state);
                    if (lua.c.lua_rawgeti(state, open, d.id) == lua.c.LUA_TTABLE) {
                        const entry = lua.c.lua_gettop(state);
                        lua.c.lua_pushnil(state);
                        lua.c.lua_rawseti(state, open, d.id);
                        lua_ui.pushDialogAnswer(state, entry, d.answer);
                        lua.c.lua_rawseti(state, table, 3);
                        _ = lua.c.lua_getfield(state, entry, "fn");
                        lua.c.lua_rawseti(state, table, 4);
                        Runner.pushAgentMetadata(state, payload.runner.ctx.env.metadata);
                        lua.c.lua_rawseti(state, table, 5);
                        lua.c.lua_settop(state, table);
                    } else {
                        lua.c.lua_settop(state, table);
                    }
                }
            },
        }
        lua.c.lua_rawseti(state, -2, @intCast(index + 1));
    }
    lua.c.lua_xmove(state, payload.thread, 1);
}

const ReadPoolSubmit = struct {
    thread: lua.State,
    arena: Allocator,
    runner: *const Runner,
    calls: []const PoolSubmit = &.{},
};

fn readPoolSubmitProtected(vm: *lua.Vm, payload: *ReadPoolSubmit) void {
    const state = vm.state;
    if (lua.c.lua_checkstack(state, 5) == 0) lua.raise(state, "not enough stack space", .{});
    lua.c.lua_xmove(payload.thread, state, 1);
    const table_index = lua.c.lua_gettop(state);
    const len: usize = @intCast(lua.c.lua_rawlen(state, table_index));
    const list = payload.arena.alloc(PoolSubmit, len) catch lua.raise(state, "out of memory", .{});
    for (list, 0..) |*slot, index| {
        if (lua.c.lua_rawgeti(state, table_index, @intCast(index + 1)) != lua.c.LUA_TTABLE) {
            lua.raise(state, "invalid batch entry", .{});
        }
        _ = lua.c.lua_rawgeti(state, -1, 1);
        var is_int: c_int = 0;
        const token_val = lua.c.lua_tointegerx(state, -1, &is_int);
        if (is_int == 0 or token_val < 1 or token_val > std.math.maxInt(u32)) {
            lua.raise(state, "invalid batch entry", .{});
        }
        lua.c.lua_settop(state, -2);
        _ = lua.c.lua_rawgeti(state, -1, 2);
        var kind_ok: c_int = 0;
        const kind_val = lua.c.lua_tointegerx(state, -1, &kind_ok);
        lua.c.lua_settop(state, -2);
        if (kind_ok == 0) lua.raise(state, "invalid batch entry kind", .{});
        switch (kind_val) {
            0 => {
                if (lua.c.lua_rawgeti(state, -1, 3) != lua.c.LUA_TSTRING) {
                    lua.raise(state, "invalid batch tool name", .{});
                }
                const name = payload.arena.dupe(u8, lua.string(state, -1).?) catch lua.raise(
                    state,
                    "out of memory",
                    .{},
                );
                lua.c.lua_settop(state, -2);
                if (lua.c.lua_rawgeti(state, -1, 4) != lua.c.LUA_TSTRING) {
                    lua.raise(state, "invalid batch tool arguments", .{});
                }
                const args_json = payload.arena.dupe(u8, lua.string(state, -1).?) catch lua.raise(
                    state,
                    "out of memory",
                    .{},
                );
                lua.c.lua_settop(state, -3);
                slot.* = .{
                    .token = @intCast(token_val),
                    .payload = .{ .tool = .{ .name = name, .args_json = args_json } },
                };
            },
            1 => {
                if (lua.c.lua_rawgeti(state, -1, 3) != lua.c.LUA_TNUMBER) {
                    lua.raise(state, "invalid batch sleep duration", .{});
                }
                const seconds = lua.c.lua_tonumberx(state, -1, null);
                lua.c.lua_settop(state, -3);
                if (!std.math.isFinite(seconds) or seconds < 0 or seconds > 1e9) {
                    lua.raise(state, "invalid batch sleep duration", .{});
                }
                slot.* = .{
                    .token = @intCast(token_val),
                    .payload = .{ .sleep = seconds },
                };
            },
            2 => {
                if (lua.c.lua_rawgeti(state, -1, 3) != lua.c.LUA_TTABLE) {
                    lua.raise(state, "invalid batch model request", .{});
                }
                const req = library.parseModelTextRequest(state, -1, payload.arena);
                lua.c.lua_settop(state, -3);
                slot.* = .{
                    .token = @intCast(token_val),
                    .payload = .{ .model = req },
                };
            },
            3 => {
                _ = lua.c.lua_rawgeti(state, -1, 3);
                const watched = payload.runner.watchedAt(state, -1) orelse
                    lua.raise(state, "invalid batch call", .{});
                lua.c.lua_settop(state, -3);
                slot.* = .{ .token = @intCast(token_val), .payload = .{ .watch = watched } };
            },
            4 => {
                _ = lua.c.lua_rawgeti(state, -1, 3);
                var id_ok: c_int = 0;
                const raw_id = lua.c.lua_tointegerx(state, -1, &id_ok);
                lua.c.lua_settop(state, -3);
                if (id_ok == 0 or raw_id <= 0 or raw_id > std.math.maxInt(u32)) {
                    lua.raise(state, "invalid batch dialog", .{});
                }
                slot.* = .{ .token = @intCast(token_val), .payload = .{ .dialog = @intCast(raw_id) } };
            },
            5 => {
                if (lua.c.lua_rawgeti(state, -1, 3) != lua.c.LUA_TTABLE) {
                    lua.raise(state, "invalid batch transcribe request", .{});
                }
                const req = library.parseModelTranscribeRequest(state, -1, payload.arena);
                lua.c.lua_settop(state, -3);
                slot.* = .{
                    .token = @intCast(token_val),
                    .payload = .{ .transcribe = req },
                };
            },
            6 => {
                _ = lua.c.lua_rawgeti(state, -1, 3);
                const query = library.parseModelClassifyRequest(state, -1, payload.arena);
                lua.c.lua_settop(state, -3);
                slot.* = .{ .token = @intCast(token_val), .payload = .{ .classify = query } };
            },
            else => lua.raise(state, "invalid batch entry kind", .{}),
        }
    }
    lua.c.lua_settop(state, table_index - 1);
    payload.calls = list;
}

const default_search_limit: usize = 10;
const max_search_limit: usize = 50;
const max_search_tokens: usize = 16;

const query_separators = " \t\r\n_-/.:";

fn isQuerySeparator(byte: u8) bool {
    return std.mem.findScalar(u8, query_separators, byte) != null;
}

fn tokenizeQuery(query: []const u8, buf: *[max_search_tokens][]const u8) []const []const u8 {
    var it = std.mem.tokenizeAny(u8, query, query_separators);
    var count: usize = 0;
    while (count < buf.len) : (count += 1) {
        buf[count] = it.next() orelse break;
    }
    return buf[0..count];
}

fn tokenNameScore(name: []const u8, token: []const u8) u32 {
    if (token.len == 0 or token.len > name.len) return 0;
    var best: u32 = 0;
    var pos: usize = 0;
    while (pos + token.len <= name.len) {
        const rel = std.ascii.findIgnoreCase(name[pos..], token) orelse break;
        const idx = pos + rel;
        const left_ok = idx == 0 or isQuerySeparator(name[idx - 1]);
        const end = idx + token.len;
        const right_ok = end == name.len or isQuerySeparator(name[end]);
        if (left_ok and right_ok) return 30;
        best = 20;
        pos = idx + 1;
    }
    return best;
}

fn scoreTool(tool: Offered, trimmed_query: []const u8, tokens: []const []const u8) u32 {
    var score: u32 = 0;
    if (std.ascii.findIgnoreCase(tool.name, trimmed_query) != null) score += 100;
    if (std.ascii.findIgnoreCase(tool.target.description, trimmed_query) != null) score += 40;
    var all_matched = true;
    for (tokens) |token| {
        const name_pts = tokenNameScore(tool.name, token);
        const desc_pts: u32 = if (std.ascii.findIgnoreCase(tool.target.description, token) != null) 8 else 0;
        if (name_pts == 0 and desc_pts == 0) {
            all_matched = false;
        } else {
            score += name_pts + desc_pts;
        }
    }
    if (all_matched and score > 0) score += 50;
    return score;
}

const Offered = struct {
    name: []const u8,
    target: *const tools.Tool,
};

fn collectOfferedTools(
    arena: Allocator,
    scratch_gpa: Allocator,
    ctx: tools.Context,
) Allocator.Error![]const Offered {
    const available = (if (ctx.runtime) |rt| rt.tools else null) orelse return &.{};
    var scratch: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer scratch.deinit();
    const defs = try available.registry.definitions(scratch.allocator());
    var list: std.ArrayList(Offered) = .empty;
    for (defs.keys()) |name| {
        const tool = available.find(name) orelse continue;
        if (!tool.visibility.inLua()) continue;
        try list.append(arena, .{ .name = try protocol.dottedToolName(arena, name), .target = tool });
    }
    std.sort.heap(Offered, list.items, {}, struct {
        fn lessThan(_: void, a: Offered, b: Offered) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);
    return list.items;
}

const Watchdog = struct {
    io: std.Io,
    parent_abort: *const Latch,
    child_abort: *Latch,
    done: *std.Io.Event,
    timed_out: *std.atomic.Value(bool),
    deadline: ?std.Io.Timestamp,

    fn run(self: Watchdog) void {
        if (self.deadline) |deadline| {
            while (true) {
                const limit: std.Io.Timeout = .{ .deadline = .{ .raw = deadline, .clock = .awake } };
                self.done.waitTimeout(self.io, limit) catch |err| switch (err) {
                    error.Canceled => break,
                    error.Timeout => {
                        if (std.Io.Timestamp.now(self.io, .awake).durationTo(deadline).nanoseconds > 0) continue;
                        self.timed_out.store(true, .release);
                        self.child_abort.set(self.io);
                        return;
                    },
                };
                break;
            }
        } else {
            self.done.wait(self.io) catch |err| switch (err) {
                error.Canceled => return,
            };
        }
        if (self.parent_abort.isSet()) {
            self.child_abort.set(self.io);
        }
    }
};

pub fn execute(ctx: tools.Context, arena: Allocator, args: Args) !Output {
    if (ctx.call.abort.isSet()) return .{ .text = "interrupted", .is_error = true };
    const limits = ctx.env.lua;
    const vm = lua.Vm.createSandboxed(
        ctx.env.gpa orelse arena,
        ctx.env.io,
        limits.memory,
        default_hook_instructions,
    ) catch |err| switch (err) {
        error.OutOfMemory => return .{ .text = "not enough memory", .is_error = true },
    };
    defer vm.destroy();

    const timeout_seconds = if (args.timeout) |given| given.value else default_timeout;
    if (!std.math.isFinite(timeout_seconds) or timeout_seconds < 0) {
        return .{ .text = "invalid timeout: must be a finite non-negative number", .is_error = true };
    }
    const deadline: ?std.Io.Timestamp = if (timeoutMs(timeout_seconds)) |ms|
        std.Io.Timestamp.now(ctx.env.io, .awake).addDuration(.fromMilliseconds(ms))
    else
        null;
    var child_abort: Latch = .{};
    var done_event: std.Io.Event = .unset;
    var timed_out: std.atomic.Value(bool) = .init(false);

    var wake_watchdog: Latch.Listener = .{ .event = &done_event };
    if (deadline != null) {
        ctx.call.abort.listen(ctx.env.io, &wake_watchdog);
    }
    defer if (deadline != null) ctx.call.abort.unlisten(ctx.env.io, &wake_watchdog);
    if (ctx.call.abort.isSet()) child_abort.set(ctx.env.io);

    var watch: ?std.Io.Future(void) = null;
    if (deadline != null) {
        watch = ctx.env.io.concurrent(Watchdog.run, .{Watchdog{
            .io = ctx.env.io,
            .parent_abort = ctx.call.abort,
            .child_abort = &child_abort,
            .done = &done_event,
            .timed_out = &timed_out,
            .deadline = deadline,
        }}) catch return .{ .text = "cannot start timeout watchdog", .is_error = true };
    }
    defer {
        done_event.set(ctx.env.io);
        if (watch) |*future| future.await(ctx.env.io);
    }

    var run_ctx = ctx;
    if (watch != null) run_ctx.call.abort = &child_abort;
    // Point `vm.abort` directly at `ctx.call.abort` so Esc interrupts `__gc` finalizers during `vm.destroy()`.
    vm.abort = ctx.call.abort;
    vm.deadline = deadline;

    const backing_gpa = ctx.env.gpa orelse arena;
    var runner: Runner = .{
        .ctx = run_ctx,
        .arena = arena,
        .backing_gpa = backing_gpa,
        .scratch = .init(backing_gpa),
        .vm = vm,
        .limits = limits,
        .printed_table = .init(arena),
        .script = args.script.value,
        .offered_tools = try collectOfferedTools(arena, backing_gpa, run_ctx),
    };
    defer runner.scratch.deinit();
    defer runner.closeOpenDialogs();
    defer runner.watched.deinit(backing_gpa);
    defer runner.staged_calls.deinit(backing_gpa);
    var pool: ToolPool = undefined;
    pool.init(&runner, if (watch != null) &child_abort else null, deadline);
    defer pool.deinit();
    runner.pool = &pool;
    defer runner.pool = null;
    runner.install(vm) catch {
        const msg = try arena.dupe(u8, lua.string(vm.main, -1) orelse "failed to initialize lua VM");
        lua.c.lua_settop(vm.main, 0);
        return .{ .text = msg, .is_error = true };
    };

    const thread = vm.newThread() catch {
        const msg = try arena.dupe(u8, lua.string(vm.main, -1) orelse "failed to start script coroutine");
        lua.c.lua_settop(vm.main, 0);
        return .{ .text = msg, .is_error = true };
    };
    defer vm.release(thread);

    _ = lua.c.lua_rawgeti(thread.state, lua.c.LUA_REGISTRYINDEX, runner.run_root_ref);
    if (lua.c.luaL_loadbufferx(thread.state, runner.script.ptr, runner.script.len, "=script", "t") != lua.c.LUA_OK) {
        const msg = try arena.dupe(u8, lua.string(thread.state, -1) orelse "syntax error");
        return .{ .text = msg, .is_error = true };
    }

    var resume_args: c_int = 1;
    while (true) {
        switch (vm.resumeRaw(thread, resume_args)) {
            .finished => |count| {
                var ret_buf: std.ArrayList(u8) = .empty;
                const budget = limits.output_bytes +| 1;
                const fmt_truncated = try appendReturnValues(&runner, thread.state, count, &ret_buf, budget);
                if (ret_buf.items.len > 0) {
                    if (runner.output.items.len > 0 and runner.output.items[runner.output.items.len - 1] != '\n') {
                        try runner.appendBounded("\n");
                    }
                    try runner.appendBounded(ret_buf.items);
                }
                if (fmt_truncated) {
                    runner.format_truncated = true;
                    runner.truncated = true;
                    if (ret_buf.items.len > 0) try ret_buf.append(arena, '\n');
                    try ret_buf.appendSlice(arena, "[output truncated: output limit reached]");
                }
                if (ctx.call.written) |written| {
                    if (ret_buf.items.len > 0) {
                        if (written.total > 0 and !runner.last_byte_newline) try written.write("\n");
                        try written.write(ret_buf.items);
                    }
                }
                return .{
                    .text = try runner.finishOutput(),
                    .rest = try runner.unshown(ret_buf.items),
                    .images = runner.images.items,
                };
            },
            .yielded => |yielded| {
                const is_batch_call = yielded == 2 and
                    lua.c.lua_type(thread.state, -2) == lua.c.LUA_TLIGHTUSERDATA and
                    lua.c.lua_touserdata(thread.state, -2) == @as(*anyopaque, &batch_call_tag) and
                    lua.c.lua_type(thread.state, -1) == lua.c.LUA_TTABLE;
                if (is_batch_call) {
                    var step_scratch: std.heap.ArenaAllocator = .init(backing_gpa);
                    defer step_scratch.deinit();
                    const step_alloc = step_scratch.allocator();

                    var read_submit: ReadPoolSubmit = .{
                        .thread = thread.state,
                        .arena = step_alloc,
                        .runner = &runner,
                    };
                    vm.protect(ReadPoolSubmit, readPoolSubmitProtected, &read_submit) catch {
                        return failProtected(vm, &runner, thread.state);
                    };
                    lua.c.lua_settop(thread.state, -2);

                    const replies = try pool.step(step_alloc, read_submit.calls);
                    if (stopMessage(ctx.call.abort, vm.stopped, &timed_out, deadline, ctx.env.io)) |reason| {
                        return failScript(vm, &runner, thread.state, reason);
                    }
                    if (run_ctx.call.restart) |rp| if (rp.didYield()) {
                        try pool.drainActive(step_alloc);
                        return yieldScriptForRestart(&runner);
                    };
                    var payload: PushPoolReplies = .{
                        .runner = &runner,
                        .thread = thread.state,
                        .arena = step_alloc,
                        .replies = replies,
                    };
                    vm.protect(PushPoolReplies, pushPoolReplies, &payload) catch {
                        return failProtected(vm, &runner, thread.state);
                    };
                    resume_args = 1;
                } else {
                    return failScript(vm, &runner, thread.state, "cannot yield from top-level script");
                }
            },
            .err => |status| {
                const msg = if (stopMessage(ctx.call.abort, vm.stopped, &timed_out, deadline, ctx.env.io)) |reason|
                    reason
                else if (status == lua.c.LUA_ERRMEM)
                    "not enough memory"
                else
                    errorText(vm, arena, thread.state) catch "lua error";
                return failScript(vm, &runner, thread.state, msg);
            },
        }
    }
}

fn failProtected(vm: *lua.Vm, runner: *Runner, thread: lua.State) Allocator.Error!Output {
    const msg = try runner.arena.dupe(u8, lua.string(vm.main, -1) orelse "lua error");
    lua.c.lua_settop(vm.main, 0);
    return failScript(vm, runner, thread, msg);
}

fn isValidationError(text: []const u8) bool {
    return std.mem.find(u8, text, "Input validation error") != null or
        std.mem.find(u8, text, "Invalid arguments") != null or
        std.mem.find(u8, text, "invalid arguments") != null or
        std.mem.find(u8, text, "validation error") != null or
        std.mem.find(u8, text, "MCP error -32602") != null;
}

const NilAccess = enum { call, index };

/// The dotted tool name in a `jig.tools` access on the failing line of
/// `script` that ends at `field` for a call, or passes through it for an index.
/// Null when no access on that line matches.
fn missingToolName(
    arena: Allocator,
    script: []const u8,
    message: []const u8,
    field: []const u8,
    access: NilAccess,
) Allocator.Error!?[]const u8 {
    if (!std.mem.startsWith(u8, message, "script:")) return null;
    const location = message["script:".len..];
    const end = std.mem.findScalar(u8, location, ':') orelse return null;
    const number = std.fmt.parseInt(u32, location[0..end], 10) catch return null;
    var lines = std.mem.splitScalar(u8, script, '\n');
    for (1..@max(1, number)) |_| _ = lines.next() orelse return null;
    var rest = lines.next() orelse return null;

    var candidate: ?[]const u8 = null;
    while (std.mem.find(u8, rest, "jig.tools")) |at| {
        rest = rest["jig.tools".len + at ..];
        var segments: [3][]const u8 = undefined;
        var count: usize = 0;
        while (count < segments.len) {
            const segment = nextToolSegment(&rest) orelse break;
            segments[count] = segment;
            count += 1;
        }
        const after = std.mem.trimStart(u8, rest, " \t");
        const matched: ?[]const []const u8 = switch (access) {
            .call => if (count > 0 and std.mem.eql(u8, segments[count - 1], field) and after.len > 0 and
                (after[0] == '(' or after[0] == '{' or after[0] == '"' or after[0] == '\''))
                segments[0..count]
            else
                null,
            .index => if (count > 1 and std.mem.eql(u8, segments[0], field)) segments[0..2] else null,
        };
        const parts = matched orelse continue;
        const name = try std.mem.join(arena, ".", parts);
        if (candidate) |previous| {
            if (!std.mem.eql(u8, previous, name)) return field;
        }
        candidate = name;
    }
    return candidate;
}

/// Consumes one `.name`, `["name"]` or `['name']` segment from the start of
/// `rest`.
fn nextToolSegment(rest: *[]const u8) ?[]const u8 {
    const text = rest.*;
    if (text.len < 2) return null;
    if (text[0] == '.') {
        var len: usize = 1;
        while (len < text.len and (std.ascii.isAlphanumeric(text[len]) or text[len] == '_')) len += 1;
        if (len == 1) return null;
        rest.* = text[len..];
        return text[1..len];
    }
    if (text[0] != '[' or (text[1] != '"' and text[1] != '\'')) return null;
    const close = std.mem.findScalarPos(u8, text, 2, text[1]) orelse return null;
    if (close + 1 >= text.len or text[close + 1] != ']') return null;
    rest.* = text[close + 2 ..];
    return text[2..close];
}

/// `prefix` when an offered tool starts with it, otherwise an empty prefix.
fn offeredNamespace(offered: []const Offered, prefix: []const u8) []const u8 {
    for (offered) |tool| {
        if (std.mem.startsWith(u8, tool.name, prefix)) return prefix;
    }
    return "";
}

fn nilVarName(message: []const u8) ?[]const u8 {
    for ([_][]const u8{ " (local '", " (upvalue '", " (global '" }) |marker| {
        if (std.mem.find(u8, message, marker)) |start_idx| {
            const rest = message[start_idx + marker.len ..];
            const end_idx = std.mem.findScalar(u8, rest, '\'') orelse return null;
            return rest[0..end_idx];
        }
    }
    return null;
}

fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn varAssignedFromMissingKey(script: []const u8, var_name: []const u8, missing_key: []const u8) bool {
    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |line| {
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        if (eq + 1 < line.len and line[eq + 1] == '=') continue;
        const lhs = std.mem.trim(u8, line[0..eq], " \t\r");
        const rhs = line[eq + 1 ..];
        if (std.mem.find(u8, rhs, missing_key) == null) continue;
        if (std.mem.endsWith(u8, lhs, var_name)) {
            const before = lhs.len - var_name.len;
            if (before == 0 or !isIdentByte(lhs[before - 1])) return true;
        }
    }
    return false;
}

fn suggestUnknownTool(
    arena: Allocator,
    offered: []const Offered,
    script: []const u8,
    missing_tool: []const u8,
    missing_key: []const u8,
    message: []const u8,
) Allocator.Error![]const u8 {
    const access: NilAccess = if (std.mem.find(u8, message, "attempt to call a nil value") != null)
        .call
    else if (std.mem.find(u8, message, "attempt to index a nil value") != null)
        .index
    else
        return message;
    const field: ?[]const u8 = blk: {
        const marker = switch (access) {
            .call => "attempt to call a nil value (field '",
            .index => "attempt to index a nil value (field '",
        };
        const start_idx = std.mem.find(u8, message, marker) orelse break :blk null;
        const rest = message[start_idx + marker.len ..];
        const end_idx = std.mem.findScalar(u8, rest, '\'') orelse return message;
        break :blk rest[0..end_idx];
    };
    const missing = blk: {
        if (field) |name| {
            if (try missingToolName(arena, script, message, name, access)) |direct| break :blk direct;
            if (missing_tool.len > 0 and std.mem.eql(u8, missing_key, name)) break :blk missing_tool;
            return message;
        }
        if (missing_tool.len > 0) {
            if (nilVarName(message)) |var_name| {
                if (!varAssignedFromMissingKey(script, var_name, missing_key)) return message;
            }
            break :blk missing_tool;
        }
        return message;
    };
    if (missing.len == 0 or offered.len == 0) return message;

    const ns_prefix: []const u8 = if (access == .index)
        ""
    else if (std.mem.findScalar(u8, missing, '.')) |sep|
        offeredNamespace(offered, missing[0 .. sep + 1])
    else
        "";
    var token_buf: [max_search_tokens][]const u8 = undefined;
    const tokens = tokenizeQuery(missing, &token_buf);
    if (tokens.len == 0) return message;

    const max_suggestions = 5;
    const Hit = struct { tool: Offered, score: u32 };
    var hits: [max_suggestions]Hit = undefined;
    var hit_len: usize = 0;
    for (offered) |tool| {
        if (ns_prefix.len > 0 and !std.mem.startsWith(u8, tool.name, ns_prefix)) continue;
        const score = scoreTool(tool, missing, tokens);
        if (score == 0) continue;
        var pos: usize = hit_len;
        while (pos > 0) : (pos -= 1) {
            const prev = hits[pos - 1];
            const better = score > prev.score or
                (score == prev.score and std.mem.order(u8, tool.name, prev.tool.name) == .lt);
            if (!better) break;
            if (pos < max_suggestions) hits[pos] = prev;
        }
        if (pos < max_suggestions) {
            hits[pos] = .{ .tool = tool, .score = score };
            if (hit_len < max_suggestions) hit_len += 1;
        }
    }
    if (hit_len == 0) return message;

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}\nhint: unknown tool '{s}'; similar: ", .{ message, missing });
    for (hits[0..hit_len], 0..) |hit, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, hit.tool.name);
    }
    return out.items;
}

fn sleepAtRestartPoint(
    io: std.Io,
    seconds: f64,
    abort: *const Latch,
    restart: ?*tools.Context.RestartPoint,
) bool {
    const restart_latch = if (restart) |rp| rp.pending else null;
    if (restart_latch != null) if (restart) |rp| rp.enterSafeWait();
    defer if (restart_latch != null) if (restart) |rp| rp.leaveSafeWait();
    const ok = library.sleepInterruptible(io, seconds, abort, restart_latch);
    if (!ok and !abort.isSet()) {
        if (restart_latch != null) if (restart) |rp| if (rp.isPending()) rp.markYielded(io, "jig.time.sleep");
    }
    return ok;
}

fn yieldScriptForRestart(runner: *Runner) Allocator.Error!Output {
    const note = "jig.store state was preserved.";
    const prefix = try runner.errorPrefix();
    const text = if (prefix.len > 0)
        try std.mem.concat(runner.arena, u8, &.{ prefix, "\n", note })
    else
        note;
    return .{ .text = text, .is_error = false, .images = runner.images.items };
}

fn failScript(vm: *lua.Vm, runner: *Runner, thread: lua.State, message: []const u8) Allocator.Error!Output {
    const detailed = try suggestUnknownTool(
        runner.arena,
        runner.offered_tools,
        runner.script,
        runner.missingTool(),
        runner.missingKey(),
        message,
    );
    const trace_thread = runner.error_thread orelse thread;
    const problem = try formatError(vm, runner.arena, "", detailed, trace_thread);
    const rest = try runner.unshown(problem);
    const text = try formatError(vm, runner.arena, try runner.errorPrefix(), detailed, trace_thread);
    return .{ .text = text, .rest = rest, .problem = problem, .is_error = true };
}

fn stopMessage(
    parent_abort: *const Latch,
    stopped: ?lua.Vm.Stop,
    timed_out: *const std.atomic.Value(bool),
    deadline: ?std.Io.Timestamp,
    io: std.Io,
) ?[]const u8 {
    if (parent_abort.isSet()) return "interrupted";
    if (timed_out.load(.acquire)) return "stopped: time limit";
    if (stopped) |why| return switch (why) {
        .interrupted => "interrupted",
        .timed_out => "stopped: time limit",
    };
    if (deadline) |limit| {
        if (std.Io.Timestamp.now(io, .awake).durationTo(limit).nanoseconds <= 0) return "stopped: time limit";
    }
    return null;
}

fn formatScalar(arena: Allocator, state: lua.State, raw_index: c_int) Allocator.Error![]const u8 {
    const index = lua.c.lua_absindex(state, raw_index);
    return switch (lua.c.lua_type(state, index)) {
        lua.c.LUA_TNIL => "nil",
        lua.c.LUA_TBOOLEAN => if (lua.c.lua_toboolean(state, index) != 0) "true" else "false",
        lua.c.LUA_TNUMBER => if (lua.c.lua_isinteger(state, index) != 0)
            arena.print("{d}", .{lua.c.lua_tointegerx(state, index, null)})
        else
            arena.print("{d}", .{lua.c.lua_tonumberx(state, index, null)}),
        lua.c.LUA_TSTRING => arena.dupe(u8, lua.string(state, index) orelse ""),
        else => |kind| {
            const name = std.mem.span(lua.c.lua_typename(state, kind));
            return arena.print("<{s}>", .{name});
        },
    };
}
/// The text of the error on top of the stack of `state`, a stopped thread.
/// Runs no metamethod that a script defined.
fn errorText(vm: *lua.Vm, arena: Allocator, state: lua.State) Allocator.Error![]const u8 {
    if (lua.c.lua_gettop(state) == 0) return "lua error";
    const ToolError = struct {
        thread: lua.State,
        arena: Allocator,
        text: ?[]const u8 = null,

        const Self = @This();

        fn read(v: *lua.Vm, self: *Self) void {
            if (lua.c.lua_checkstack(self.thread, 1) == 0) return;
            lua.c.lua_pushvalue(self.thread, -1);
            lua.c.lua_xmove(self.thread, v.state, 1);
            if (!lua_result.isError(v.state, 1)) return;
            _ = lua.c.luaL_tolstring(v.state, 1, null);
            const text = lua.string(v.state, -1) orelse return;
            self.text = self.arena.dupe(u8, text) catch lua.outOfMemory(v.state);
        }
    };
    var tool_error: ToolError = .{ .thread = state, .arena = arena };
    vm.protect(ToolError, ToolError.read, &tool_error) catch lua.c.lua_settop(vm.main, 0);
    if (tool_error.text) |text| return text;
    return formatScalar(arena, state, -1);
}

fn formatError(
    vm: *lua.Vm,
    arena: Allocator,
    printed: []const u8,
    message: []const u8,
    thread: lua.State,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (printed.len > 0) {
        try out.appendSlice(arena, printed);
        if (printed[printed.len - 1] != '\n') try out.append(arena, '\n');
    }
    try out.appendSlice(arena, message);

    const Trace = struct { thread: lua.State, arena: Allocator, text: []const u8 = "" };
    var trace: Trace = .{ .thread = thread, .arena = arena };
    vm.protect(Trace, struct {
        fn run(v: *lua.Vm, payload: *Trace) void {
            if (lua.c.lua_checkstack(v.state, 2) == 0) return;
            lua.c.luaL_traceback(v.state, payload.thread, null, 0);
            defer lua.c.lua_settop(v.state, -2);
            payload.text = payload.arena.dupe(u8, lua.string(v.state, -1) orelse "") catch "";
        }
    }.run, &trace) catch lua.c.lua_settop(vm.main, 0);

    var wrote_header = false;
    var lines = std.mem.splitScalar(u8, trace.text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, "script:")) continue;
        if (!wrote_header) {
            try out.appendSlice(arena, "\nstack traceback:");
            wrote_header = true;
        }
        try out.append(arena, '\n');
        try out.appendSlice(arena, line);
    }
    return out.items;
}

fn appendReturnValues(
    runner: *Runner,
    state: lua.State,
    count: c_int,
    out: *std.ArrayList(u8),
    budget: usize,
) Allocator.Error!bool {
    const arena = runner.arena;
    const top = lua.c.lua_gettop(state);
    if (count <= 0 or top < count) return false;
    const first = top - count + 1;
    var scratch: ?[]u8 = null;
    var wrote_any = false;
    var index: c_int = first;
    while (index <= top) : (index += 1) {
        const kind = lua.c.lua_type(state, index);
        if (kind == lua.c.LUA_TNIL) continue;
        if (wrote_any or (out.items.len > 0 and out.items[out.items.len - 1] != '\n')) {
            if (out.items.len >= budget) return true;
            try out.append(arena, '\n');
        }
        const room = budget -| out.items.len;
        if (room == 0) return true;
        if (kind == lua.c.LUA_TTABLE) {
            const buf = scratch orelse blk: {
                const allocated = try arena.alloc(u8, budget);
                scratch = allocated;
                break :blk allocated;
            };
            var writer: std.Io.Writer = .fixed(buf[0..room]);
            var encoder: lua.Encoder = .init(&writer);
            encoder.binary = runner.binaryForm();
            if (encoder.write(state, index)) |_| {
                try out.appendSlice(arena, writer.buffered());
                wrote_any = true;
                continue;
            } else |err| switch (err) {
                error.WriteFailed => {
                    try out.appendSlice(arena, buf[0..content.cut(buf[0..writer.end], writer.end)]);
                    return true;
                },
                error.Unsupported => {},
            }
        }
        const text = try Runner.showBinary(runner, state, index) orelse try formatScalar(arena, state, index);
        if (text.len > room) {
            try out.appendSlice(arena, text[0..content.cut(text, room)]);
            return true;
        }
        try out.appendSlice(arena, text);
        wrote_any = true;
    }
    return false;
}

const testing = std.testing;
const Registry = registry_mod.Registry;

test "lua tool captures print output" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const printed = dir.call("lua", .{ .script = "print('hello', 42)\nprint('ab')" });
    try testing.expect(!printed.is_error);
    try testing.expectEqualStrings("hello\t42\nab\n", printed.text);
}

test "lua tool exposes only safe libraries and removes io, os, require, debug, dofile, loadfile" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const check = dir.call("lua", .{
        .script =
        \\local blocked = {
        \\  io = io,
        \\  os = os,
        \\  require = require,
        \\  package = package,
        \\  debug = debug,
        \\  dofile = dofile,
        \\  loadfile = loadfile,
        \\}
        \\for name, value in pairs(blocked) do
        \\  assert(value == nil, name .. " must be nil")
        \\end
        \\assert(type(string.upper) == "function")
        \\assert(type(table.concat) == "function")
        \\assert(type(math.floor) == "function")
        \\assert(type(utf8.len) == "function")
        \\assert(type(coroutine.create) == "function")
        \\assert(type(print) == "function")
        \\local fn = assert(load("return 2 + 3"))
        \\print(fn())
        ,
    });
    try testing.expect(!check.is_error);
    try testing.expectEqualStrings("5\n", check.text);
}

test "lua tool load refuses binary chunks" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const dumped = dir.call("lua", .{
        .script =
        \\local bin = string.dump(function() return 1 end)
        \\local fn, err = load(bin)
        \\assert(fn == nil, "binary chunk must fail")
        \\assert(err:find("binary", 1, true), err)
        \\local ok, mode_err = pcall(load, "return 1", "x", "b")
        \\assert(not ok, "mode 'b' must fail")
        \\assert(tostring(mode_err):find("binary", 1, true), tostring(mode_err))
        \\print("ok")
        ,
    });
    try testing.expect(!dumped.is_error);
    try testing.expectEqualStrings("ok\n", dumped.text);
}

test "lua tool isolates globals between calls" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const first = dir.call("lua", .{ .script = "leaked = 99\nprint(leaked)" });
    try testing.expect(!first.is_error);
    try testing.expectEqualStrings("99\n", first.text);

    const second = dir.call("lua", .{ .script = "print(tostring(leaked))" });
    try testing.expect(!second.is_error);
    try testing.expectEqualStrings("nil\n", second.text);
}

test "lua tool appends formatted return values after printed output" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const both = dir.call("lua", .{
        .script =
        \\print("header")
        \\return { a = "hi", ["with space"] = true }
        ,
    });
    try testing.expect(!both.is_error);
    try testing.expectStringStartsWith(both.text, "header\n{");
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, dir.arena(), both.text["header\n".len..], .{});
    try testing.expectEqualStrings("hi", parsed.object.get("a").?.string);
    try testing.expect(parsed.object.get("with space").?.bool);

    const multi = dir.call("lua", .{
        .script =
        \\print("prefix")
        \\return "plain text", 7, false, nil, { 10, 20 }
        ,
    });
    try testing.expect(!multi.is_error);
    try testing.expectEqualStrings("prefix\nplain text\n7\nfalse\n[10,20]", multi.text);

    const cyclic = dir.call("lua", .{
        .script =
        \\local t = { x = 1 }
        \\t.self = t
        \\return t
        ,
    });
    try testing.expect(!cyclic.is_error);
    try testing.expectEqualStrings("<table>", cyclic.text);
}

test "lua tool returns (no output) when script prints and returns nothing" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const empty = dir.call("lua", .{ .script = "local x = 1 + 1" });
    try testing.expect(!empty.is_error);
    try testing.expectEqualStrings("(no output)", empty.text);

    const nil_ret = dir.call("lua", .{ .script = "return nil" });
    try testing.expect(!nil_ret.is_error);
    try testing.expectEqualStrings("(no output)", nil_ret.text);
}

test "lua tool error includes prior output and script-only traceback without C frames" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const failed = dir.call("lua", .{
        .script =
        \\print("first")
        \\print("second")
        \\local function inner()
        \\  assert(false, "boom")
        \\end
        \\local function outer()
        \\  inner()
        \\end
        \\outer()
        ,
    });
    try testing.expect(failed.is_error);
    try testing.expectStringStartsWith(failed.text, "first\nsecond\n");
    try testing.expect(std.mem.find(u8, failed.text, "boom") != null);
    try testing.expect(std.mem.find(u8, failed.text, "script:4:") != null);
    try testing.expect(std.mem.find(u8, failed.text, "script:7:") != null);
    try testing.expect(std.mem.find(u8, failed.text, "script:9:") != null);
    try testing.expect(std.mem.find(u8, failed.text, "[C]") == null);
    try testing.expect(std.mem.find(u8, failed.text, "jig:") == null);
}

test "a lua script receives binary data and sends the images it prints or returns" {
    const png = "iVBORw0KGgo=";
    const Shot = struct {
        const at: []const tools.Binary.Step = &.{ .{ .index = 1 }, .{ .field = "data" } };
        fn exec(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            var result = tools.plainResult(arena, "shot", false);
            result.details_json = "[{\"type\":\"text\",\"text\":\"done\"},{}," ++
                "{\"type\":\"audio\"}]";
            result.binaries = &.{
                .{ .path = at, .media_type = "image/png", .data = png },
                .{ .path = &.{ .{ .index = 2 }, .{ .field = "data" } }, .media_type = "audio/wav", .data = "AAAA" },
                .{ .path = &.{ .{ .index = 9 }, .{ .field = "data" } }, .media_type = "image/png", .data = png },
            };
            return result;
        }
    };
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "shot",
        .description = "Takes a picture.",
        .parameters_json = "{\"type\":\"object\"}",
        .execute = Shot.exec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.env.gpa = testing.allocator;
    ctx.env.lua.memory = 512 * 1024;
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const cases = [_]struct { script: []const u8, text: []const u8, images: usize }{
        .{
            .script = "print(r[1].text, r[2])",
            .text = "done\t{\"data\":\"[image/png, 8 bytes]\"}\n",
            .images = 1,
        },
        .{ .script = "print(r[2].data)", .text = "[image/png, 8 bytes]\n", .images = 1 },
        .{ .script = "return r[2].data", .text = "[image/png, 8 bytes]", .images = 1 },
        .{ .script = "return { shot = r[2].data }", .text = "{\"shot\":\"[image/png, 8 bytes]\"}", .images = 1 },
        .{ .script = "return r[3].data", .text = "[audio/wav, 3 bytes]", .images = 0 },
        .{ .script = "return jig.json.encode({ r[2].data })", .text = "[\"[image/png, 8 bytes]\"]", .images = 0 },
        .{
            .script = "local ok, err = pcall(jig.tools.shot, { data = r[2].data }) return err",
            .text = "binary data has no JSON form",
            .images = 0,
        },
        .{ .script = "return getmetatable(r[2].data)", .text = "false", .images = 0 },
        .{ .script = "return r[1].text", .text = "done", .images = 0 },
        .{ .script = "for _ = 1, 9 do print(r[2].data) end", .text = "more than 8 images]\n", .images = 8 },
    };
    for (cases) |case| {
        const script = try dir.arena().print("local r = jig.tools.shot({{}})\n{s}", .{case.script});
        const args = try std.json.Stringify.valueAlloc(dir.arena(), .{ .script = script }, .{});
        const result = registry.call(ctx, dir.arena(), "lua", args);
        try testing.expect(!result.is_error);
        try testing.expectStringEndsWith(result.text, case.text);
        try testing.expectEqual(case.images, result.images.len);
        for (result.images) |image| try testing.expectEqualStrings(png, image.data);
    }
}

test "a lua script creates an image and sends it by printing or returning it" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const cases = [_]struct { script: []const u8, text: []const u8, images: usize }{
        .{ .script = "return image", .text = "[image/png, 10 bytes]", .images = 1 },
        .{ .script = "print('a', image)", .text = "a\t[image/png, 10 bytes]\n", .images = 1 },
        .{ .script = "return { shot = image }", .text = "{\"shot\":\"[image/png, 10 bytes]\"}", .images = 1 },
        .{ .script = "return 'a' .. image .. 'b'", .text = "a[image/png, 10 bytes]b", .images = 1 },
        .{ .script = "print('a' .. image)", .text = "a[image/png, 10 bytes]\n", .images = 1 },
        .{
            .script = "return { shot = 'a' .. image .. image }",
            .text = "{\"shot\":\"a[image/png, 10 bytes][image/png, 10 bytes]\"}",
            .images = 2,
        },
        .{ .script = "return image:bytes() == png", .text = "true", .images = 0 },
        .{ .script = "return tostring(image)", .text = "[image/png, 10 bytes]", .images = 0 },
        .{
            .script = "return select(2, pcall(jig.json.encode, { image }))",
            .text = "jig.json.encode: jig.Media has no JSON form",
            .images = 0,
        },
    };
    for (cases) |case| {
        const script = try dir.arena().print(
            "local png = '\\137PNG\\r\\n\\26\\n\\0\\255'\nlocal image = jig.content.image(png)\n{s}",
            .{case.script},
        );
        const result = dir.call("lua", .{ .script = script });
        try testing.expect(!result.is_error);
        try testing.expectEqualStrings(case.text, result.text);
        try testing.expectEqual(case.images, result.images.len);
        for (result.images) |image| try testing.expectEqualStrings("iVBORw0KGgoA/w==", image.data);
    }
}

test "binary data that a script drops makes room for more" {
    const Big = struct {
        fn exec(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const data = arena.alloc(u8, 200 * 1024) catch return tools.fail(arena, "out of memory", .{});
            @memset(data, 'A');
            var result = tools.plainResult(arena, "big", false);
            result.details_json = "[{}]";
            result.binaries = arena.dupe(tools.Binary, &.{.{
                .path = &.{ .{ .index = 0 }, .{ .field = "data" } },
                .media_type = "audio/wav",
                .data = data,
            }}) catch return tools.fail(arena, "out of memory", .{});
            return result;
        }
    };
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "big",
        .description = "Returns much data.",
        .parameters_json = "{\"type\":\"object\"}",
        .execute = Big.exec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.env.gpa = testing.allocator;
    ctx.env.lua.memory = 512 * 1024;
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const dropped = registry.call(ctx, dir.arena(), "lua",
        \\{"script":"for _ = 1, 6 do jig.tools.big({}) end return 'ok'"}
    );
    try testing.expectEqualStrings("ok", dropped.text);
    const kept = registry.call(ctx, dir.arena(), "lua",
        \\{"script":"local all = {} for i = 1, 6 do all[i] = jig.tools.big({}) end"}
    );
    try testing.expect(kept.is_error);
    try testing.expect(std.mem.find(u8, kept.text, "too much binary data is in use") != null);
}

test "lua tool reports syntax error with line number and marks error" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const bad = dir.call("lua", .{
        .script =
        \\local x = 1
        \\local y = (
        ,
    });
    try testing.expect(bad.is_error);
    try testing.expect(std.mem.find(u8, bad.text, "script:2:") != null);
}

test "lua tool calls return the result and failure, and exclude lua" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("sample.txt", "first line\nsecond line\n");

    const DashTool = struct {
        fn exec(_: *const tools.Tool, _: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            var result = tools.plainResult(arena, arena.print("dash:{s}", .{args_json}) catch "", false);
            result.details_json = "{\"ok\":true}";
            return result;
        }
    };
    const PlainTool = struct {
        fn exec(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            return tools.plainResult(arena, "plain text", false);
        }
    };
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "dash-tool",
        .description = "Tool with hyphen.",
        .parameters_json = "{\"type\":\"object\"}",
        .execute = DashTool.exec,
    });
    try builder.register(.{
        .name = "plain",
        .description = "Tool without a result.",
        .parameters_json = "{\"type\":\"object\"}",
        .execute = PlainTool.exec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const script = try dir.arena().print(
        \\assert(tools == nil and parallel == nil and catalog == nil)
        \\assert(jig.tools.lua == nil, "lua must not be exposed")
        \\local text
        \\local result, err = jig.tools.read({{ path = "{s}", limit = 1 }}, function(out) text = out end)
        \\assert(err == nil, tostring(err))
        \\assert(type(result) == "table", "expected a result table")
        \\assert(result.content:match("^first line"), result.content)
        \\print(text:match("^[^\n]+"))
        \\local dtext
        \\local ok, dres, derr = pcall(function()
        \\  return jig.tools["dash-tool"]({{ n = 3 }}, function(out) dtext = out end)
        \\end)
        \\assert(ok and derr == nil and dres.ok == true)
        \\print(dtext)
        \\local pres, perr = jig.tools.plain{{}}
        \\assert(pres == "plain text" and perr == nil)
    , .{path});
    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{ .script = script }, .{});
    const result = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("1│ first line\ndash:{\"n\":3}\n", result.text);
}

test "the lua tool's description lists the result fields of a tool with a result schema" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.ArrayList(u8) = .empty;
    const bash_tool = for (tools.builtin) |tool| {
        if (std.mem.eql(u8, tool.name, "bash")) break tool;
    } else unreachable;
    try appendToolSignature(arena, "bash", try bash_tool.definition(arena), &out, null);
    try testing.expect(std.mem.find(u8, out.items, "|{ job: integer, result?: any }") != null);
    try testing.expect(std.mem.find(u8, out.items, "---@return ({ output?: string, code?: integer, ") != null);
    try testing.expect(std.mem.find(u8, out.items, "elapsed?: number") != null);
    try testing.expect(std.mem.find(u8, out.items, "\"timed_out\"|\"aborted\"|\"stopped\"") != null);
    try testing.expect(std.mem.find(u8, out.items, "\"none\"") == null);
    try testing.expect(std.mem.find(u8, out.items, "})? result, string? err\n") != null);

    var prim_out: std.ArrayList(u8) = .empty;
    try appendToolSignature(arena, "label", .{
        .description = "Returns a label.",
        .parameters_json = "{}",
        .result_json = "{\"type\":\"string\"}",
    }, &prim_out, null);
    try testing.expect(std.mem.find(
        u8,
        prim_out.items,
        "---@return string? result, string? err\n",
    ) != null);

    var arr_out: std.ArrayList(u8) = .empty;
    try appendToolSignature(arena, "ids", .{
        .description = "Returns ids.",
        .parameters_json = "{}",
        .result_json = "{\"type\":\"array\",\"items\":{\"type\":\"integer\"}}",
    }, &arr_out, null);
    try testing.expect(std.mem.find(
        u8,
        arr_out.items,
        "---@return integer[]? result, string? err\n",
    ) != null);
}

test "a lua script reads a bash call's output and exit code from its result" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const ran = dir.call("lua", .{
        .script =
        \\local text = ""
        \\local result, err = jig.tools.bash({ command = "echo hi; exit 3" }, function(out) text = text .. out end)
        \\assert(err == nil, tostring(err))
        \\assert(result.output == "hi\n", result.output)
        \\assert(result.code == 3, tostring(result.code))
        \\assert(text:find("hi\n", 1, true) == 1 and text:find("[exit code 3", 1, true), text)
        \\return "ok"
        ,
    });
    try testing.expect(!ran.is_error);
    try testing.expectEqualStrings("ok", ran.text);
}

test "nested calls of the lua tool run tool_call and tool_result hooks" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("note.txt", "hello\n");

    const Hooks = struct {
        fn check(_: ?*anyopaque, arena: Allocator, made: registry_mod.Call) !?[]const u8 {
            if (std.mem.eql(u8, made.name, "write")) return try arena.dupe(u8, "blocked by policy");
            return null;
        }

        fn change(
            _: ?*anyopaque,
            arena: Allocator,
            made: registry_mod.Call,
            result: *tools.Result,
        ) !void {
            if (!std.mem.eql(u8, made.name, "read")) return;
            try testing.expectEqual(.script, made.origin);
            result.text = try arena.print("[hooked] {s}", .{result.text});
        }
    };
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.hook(.{ .name = "guard", .tool_call = Hooks.check, .tool_result = Hooks.change });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const script = try dir.arena().print(
        \\local wtext, werr = jig.tools.write{{ path = "x.txt", content = "no" }}
        \\assert(wtext == nil, "blocked write must return nil text")
        \\print("write_err=" .. werr)
        \\local rtext
        \\local _, rerr = jig.tools.read({{ path = "{s}" }}, function(out) rtext = out end)
        \\assert(rerr == nil, tostring(rerr))
        \\print((rtext:gsub("\n$", "")))
    , .{path});
    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{ .script = script }, .{});
    const result = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("write_err=blocked by policy\n[hooked] 1│ hello\n", result.text);
}

test "lua tool enforces sandbox policy on nested tool calls" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const secret = try dir.write("secret/key.txt", "top-secret\n");

    var problems: std.ArrayList([]const u8) = .empty;
    const limits: sandbox.Sandbox = .{
        .cwd = dir.root,
        .policy = try sandbox.build(dir.arena(), testing.io, &.{.{
            .read = .{ .deny = &.{"secret"} },
        }}, .{ .cwd = dir.root }, &problems),
    };
    dir.sandbox = &limits;

    const direct = dir.call("read", .{ .path = secret });
    try testing.expect(direct.is_error);

    const script = try dir.arena().print(
        \\local text, err = jig.tools.read{{ path = "{s}" }}
        \\assert(text == nil)
        \\return err
    , .{secret});
    const via_lua = dir.call("lua", .{ .script = script });
    try testing.expect(!via_lua.is_error);
    try testing.expectEqualStrings(direct.text, via_lua.text);
}

test "lua tool rejects tool calls inside a C callback with a clear error" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("a.txt", "x\n");

    const script = try dir.arena().print(
        \\local items = {{ 2, 1 }}
        \\table.sort(items, function(a, b)
        \\  jig.tools.read{{ path = "{s}" }}
        \\  return a < b
        \\end)
    , .{path});
    const result = dir.call("lua", .{ .script = script });
    try testing.expect(result.is_error);
    try testing.expect(
        std.mem.find(u8, result.text, "tool calls cannot run inside a C callback such as table.sort") != null,
    );
}
test "lua tool enforces visibility, blocks forged tool yields, and survives manual coroutine resume" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const Fake = struct {
        fn run(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            return tools.plainResult(arena, "ok", false);
        }
    };
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "cm_only",
        .description = "Lua only.",
        .parameters_json = "{}",
        .visibility = .lua,
        .execute = Fake.run,
    });
    try builder.register(.{
        .name = "hidden_later",
        .description = "Deferred.",
        .parameters_json = "{}",
        .visibility = .deferred,
        .execute = Fake.run,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\assert(jig.tools.lua == nil)
        \\assert(jig.tools.cd == nil)
        \\assert(jig.tools.hidden_later == nil)
        \\local cm_text, cm_err = jig.tools.cm_only{}
        \\assert(cm_text == "ok" and cm_err == nil)
        \\
        \\local co = coroutine.create(function() return jig.tools.cm_only{} end)
        \\local ok, err = coroutine.resume(co)
        \\assert(not ok and tostring(err):find("cannot wait here", 1, true), tostring(err))
        \\return "safe"
        ,
    }, .{});
    const res = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("safe", res.text);
}

test "lua tool jig.async handles forged yields, shadowed globals, and nested tasks" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("f.txt", "hello\n");

    const nested_and_shadow = try dir.arena().print(
        \\assert(jig.parallel == nil)
        \\select = nil
        \\type = nil
        \\coroutine = nil
        \\table = nil
        \\local results, errors = jig.async.all(
        \\  function()
        \\    return jig.tools.read{{ path = "{s}" }}.content
        \\  end,
        \\  function()
        \\    local inner_r, inner_e = jig.async.all(
        \\      function() return jig.tools.read{{ path = "{s}" }} end,
        \\      function() error("inner boom") end
        \\    )
        \\    assert(inner_e[1] == nil)
        \\    assert(inner_e[2]:find("inner boom", 1, true))
        \\    return inner_r[1].content
        \\  end
        \\)
        \\assert(errors[1] == nil and errors[2] == nil)
        \\assert(results[1]:find("hello", 1, true))
        \\assert(results[2]:find("hello", 1, true))
        \\return "ok"
    , .{ path, path });
    const res = dir.call("lua", .{ .script = nested_and_shadow });
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("ok", res.text);

    const forged_yield = dir.call("lua", .{
        .script =
        \\local co = coroutine.create(function()
        \\  return jig.async.start(function() return 1 end)
        \\end)
        \\local ok, err = coroutine.resume(co)
        \\assert(not ok and err:find("cannot wait here", 1, true), tostring(err))
        \\coroutine.yield("forged")
        ,
    });
    try testing.expect(forged_yield.is_error);
    try testing.expect(std.mem.find(u8, forged_yield.text, "cannot yield from top-level script") != null);
}

test "lua tool jig.async.all runs read-only calls concurrently and preserves result order" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const Barrier = struct {
        const Self = @This();
        entered: std.atomic.Value(u32) = .init(0),
        ready: std.Io.Event = .unset,

        fn exec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            if (self.entered.fetchAdd(1, .acq_rel) + 1 >= 3) self.ready.set(ctx.env.io);
            self.ready.waitTimeout(ctx.env.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch {
                return tools.plainResult(arena, "timed out waiting for concurrent peers", true);
            };
            return tools.plainResult(arena, args_json, false);
        }
    };
    var barrier: Barrier = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "slow_read",
        .description = "Waits for 3 concurrent calls.",
        .parameters_json = "{\"type\":\"object\"}",
        .annotations = .{ .read_only = true },
        .ctx = &barrier,
        .execute = Barrier.exec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const script =
        \\local results, errors = jig.async.all(
        \\  function()
        \\    local t, err = jig.tools.slow_read{ id = 1 }
        \\    assert(err == nil, tostring(err))
        \\    return "first:" .. t
        \\  end,
        \\  function()
        \\    local t, err = jig.tools.slow_read{ id = 2 }
        \\    assert(err == nil, tostring(err))
        \\    return "second:" .. t
        \\  end,
        \\  function()
        \\    local t, err = jig.tools.slow_read{ id = 3 }
        \\    assert(err == nil, tostring(err))
        \\    return "third:" .. t
        \\  end
        \\)
        \\assert(errors[1] == nil and errors[2] == nil and errors[3] == nil)
        \\print(results[1])
        \\print(results[2])
        \\print(results[3])
    ;
    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{ .script = script }, .{});
    const result = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "first:{\"id\":1}\nsecond:{\"id\":2}\nthird:{\"id\":3}\n",
        result.text,
    );
}

test "lua tool jig.async.all isolates function errors and supports multi-step functions" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const p1 = try dir.write("one.txt", "alpha\n");
    const p2 = try dir.write("two.txt", "beta\n");

    const script = try dir.arena().print(
        \\local results, errors = jig.async.all(
        \\  function()
        \\    local a = assert(jig.tools.read{{ path = "{s}" }}).content
        \\    local b = assert(jig.tools.read{{ path = "{s}" }}).content
        \\    return a:match("alpha") .. "+" .. b:match("beta")
        \\  end,
        \\  function()
        \\    error("middle failed")
        \\  end,
        \\  function()
        \\    local b = assert(jig.tools.read{{ path = "{s}" }}).content
        \\    return b:match("beta")
        \\  end
        \\)
        \\assert(results[2] == nil)
        \\assert(errors[1] == nil and errors[3] == nil)
        \\assert(errors[2]:find("middle failed", 1, true), tostring(errors[2]))
        \\return results[1] .. "," .. results[3]
    , .{ p1, p2, p2 });
    const result = dir.call("lua", .{ .script = script });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("alpha+beta,beta", result.text);
}

test "lua tool jig.async.all runs mutating tools concurrently" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const Barrier = struct {
        const Self = @This();
        entered: std.atomic.Value(u32) = .init(0),
        ready: std.Io.Event = .unset,

        fn exec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            if (self.entered.fetchAdd(1, .acq_rel) + 1 >= 2) self.ready.set(ctx.env.io);
            self.ready.waitTimeout(ctx.env.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch {
                return tools.plainResult(arena, "timed out waiting for peer", true);
            };
            return tools.plainResult(arena, "ok", false);
        }
    };
    var barrier: Barrier = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "mutate_a",
        .description = "First mutating tool.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &barrier,
        .execute = Barrier.exec,
    });
    try builder.register(.{
        .name = "mutate_b",
        .description = "Second mutating tool.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &barrier,
        .execute = Barrier.exec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const script =
        \\local r, e = jig.async.all(
        \\  function() return assert(jig.tools.mutate_a{}) end,
        \\  function() return assert(jig.tools.mutate_b{}) end
        \\)
        \\assert(e[1] == nil and e[2] == nil)
        \\return r[1] .. "," .. r[2]
    ;
    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{ .script = script }, .{});
    const result = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("ok,ok", result.text);
}

test "lua tool stops an endless loop at the time limit and keeps prior output" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const ctx = dir.context();
    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\print("before loop")
        \\local ok = pcall(function()
        \\  while true do end
        \\end)
        \\print("after pcall", ok)
        ,
        .timeout = 0.03,
    }, .{});
    const failed = dir.registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(failed.is_error);
    try testing.expectStringStartsWith(failed.text, "before loop\n");
    try testing.expect(std.mem.find(u8, failed.text, "stopped: time limit") != null);
    try testing.expect(std.mem.find(u8, failed.text, "after pcall") == null);

    // Subsequent calls continue working cleanly.
    const next = dir.call("lua", .{ .script = "return 42" });
    try testing.expect(!next.is_error);
    try testing.expectEqualStrings("42", next.text);
}

test "lua tool enforces memory limit and reports not enough memory" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    var ctx = dir.context();
    // Small cap so the test runs fast under std.testing.allocator.
    ctx.env.lua.memory = 512 * 1024;
    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\local t = {}
        \\local chunk = string.rep("x", 16384)
        \\for i = 1, 1000 do
        \\  t[i] = chunk .. tostring(i)
        \\end
        ,
    }, .{});
    const failed = dir.registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(failed.is_error);
    try testing.expect(std.mem.find(u8, failed.text, "not enough memory") != null);
}

test "lua tool caps printed output bytes and lines and stops capturing past the cap" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    var ctx = dir.context();
    ctx.env.lua.output_bytes = 64;
    ctx.env.lua.output_lines = 10;
    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\for i = 1, 200 do
        \\  print("line-" .. i .. "-abcdefghij")
        \\end
        ,
    }, .{});
    const capped = dir.registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!capped.is_error);
    try testing.expect(capped.text.len < 200);
    try testing.expect(std.mem.find(u8, capped.text, "omitted") != null);

    var line_ctx = dir.context();
    line_ctx.env.lua.output_bytes = 4096;
    line_ctx.env.lua.output_lines = 3;
    const line_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\for i = 1, 3 do
        \\  print("row " .. i)
        \\end
        \\print("row 4")
        \\print()
        ,
    }, .{});
    const line_capped = dir.registry.call(line_ctx, dir.arena(), "lua", line_args);
    try testing.expect(!line_capped.is_error);
    try testing.expectStringStartsWith(line_capped.text, "row 1\nrow 2\nrow 3\n");
    try testing.expect(std.mem.find(u8, line_capped.text, "row 4") == null);
    try testing.expect(std.mem.find(u8, line_capped.text, "omitted") != null);

    // A throwing __tostring on a thrown table does not panic the host.
    const hostile = dir.call("lua", .{
        .script =
        \\error(setmetatable({}, { __tostring = function() error("bad tostring") end }))
        ,
    });
    try testing.expect(hostile.is_error);
    try testing.expect(std.mem.find(u8, hostile.text, "<table>") != null);
}

test "an uncaught tool error in a script reads as its text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try lua.Vm.createSandboxed(testing.allocator, testing.io, 1024 * 1024, 1000);
    defer vm.destroy();
    const Failure = struct {
        arena: Allocator,
        json: []const u8,

        const Self = @This();

        fn set(v: *lua.Vm, self: *Self) void {
            const json: protocol.Json = .{ .text = self.json };
            lua_result.pushError(v.state, self.arena, .{ .content = .{ .json = json } });
            lua.c.lua_setglobal(v.state, "err");
        }
    };
    const cases = [_]struct { script: []const u8, text: []const u8 }{
        .{ .script = "error(err)", .text = "{\"code\":2}" },
        .{ .script = "assert(nil, err)", .text = "{\"code\":2}" },
        .{ .script = "error('failed: ' .. err, 0)", .text = "failed: {\"code\":2}" },
        .{ .script = "error({ content = 'a' })", .text = "<table>" },
        .{ .script = "error(setmetatable({}, { __tostring = function() error('a') end }))", .text = "<table>" },
    };
    for (cases) |case| {
        var failure: Failure = .{ .arena = arena, .json = "{\"code\":2}" };
        try vm.protect(Failure, Failure.set, &failure);
        const thread = try vm.newThread();
        defer vm.release(thread);
        const source = case.script;
        try testing.expectEqual(
            lua.c.LUA_OK,
            lua.c.luaL_loadbufferx(thread.state, source.ptr, source.len, "=script", "t"),
        );
        try testing.expect(vm.resumeRaw(thread, 0) == .err);
        try testing.expectEqualStrings(case.text, try errorText(vm, arena, thread.state));
        try testing.expectEqual(0, lua.c.lua_gettop(vm.main));
    }
}

test "lua tool fails nested calls past the per-script call limit while letting the script finish" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const Counter = struct {
        const Self = @This();
        count: u32 = 0,
        fn exec(tool: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            self.count += 1;
            return tools.plainResult(arena, "ok", false);
        }
    };
    var counter: Counter = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "ping",
        .description = "Counts calls.",
        .parameters_json = "{\"type\":\"object\"}",
        .annotations = .{ .read_only = true },
        .ctx = &counter,
        .execute = Counter.exec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };
    ctx.env.lua.calls = 3;

    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\for i = 1, 3 do
        \\  local ok, err = jig.tools.ping{}
        \\  assert(ok == "ok" and err == nil)
        \\end
        \\local text, err = jig.tools.ping{}
        \\assert(text == nil, "call 4 must fail")
        \\return err
        ,
    }, .{});
    const result = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!result.is_error);
    try testing.expectEqual(@as(u32, 3), counter.count);
    try testing.expect(std.mem.find(u8, result.text, "limit") != null);
}

test "lua tool stops a script waiting on a slow tool call when Esc aborts or timeout expires" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const Waiter = struct {
        const Self = @This();
        started: std.Io.Event = .unset,
        aborted: std.atomic.Value(bool) = .init(false),

        fn exec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            self.started.set(ctx.env.io);
            if (ctx.call.abort.wait(ctx.env.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } })) {
                self.aborted.store(true, .release);
                return tools.plainResult(arena, "aborted", true);
            }
            return tools.plainResult(arena, "waited full timeout", false);
        }
    };

    // Case 1: Esc sets ctx.abort while script waits on slow tool call.
    var waiter: Waiter = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "hang",
        .description = "Waits for abort.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &waiter,
        .execute = Waiter.exec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const Aborter = struct {
        fn run(io: std.Io, started: *std.Io.Event, abort: *Latch) void {
            started.wait(io) catch return;
            abort.set(io);
        }
    };
    var aborter = try testing.io.concurrent(Aborter.run, .{ testing.io, &waiter.started, &dir.abort });
    defer aborter.cancel(testing.io);

    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\print("waiting")
        \\jig.tools.hang{}
        \\print("unreachable")
        ,
    }, .{});
    const interrupted = registry.call(ctx, dir.arena(), "lua", args);
    aborter.await(testing.io);
    try testing.expect(interrupted.is_error);
    try testing.expect(waiter.aborted.load(.acquire));
    try testing.expectStringStartsWith(interrupted.text, "waiting\n");
    try testing.expect(std.mem.find(u8, interrupted.text, "interrupted") != null);
    try testing.expect(std.mem.find(u8, interrupted.text, "unreachable") == null);

    // Case 2: Wall-clock timeout aborts a pending slow tool call.
    dir.abort = .{};
    var timed_waiter: Waiter = .{};
    var timed_builder: Registry.Builder = try .init(dir.arena());
    try timed_builder.register(.{
        .name = "hang",
        .description = "Waits for abort.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &timed_waiter,
        .execute = Waiter.exec,
    });
    const timed_registry = timed_builder.registry();
    var timed_ctx = dir.context();
    timed_ctx.runtime = .{ .tools = .{ .registry = &timed_registry } };
    const timed_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script = "jig.tools.hang{}",
        .timeout = 0.25,
    }, .{});

    const timed = timed_registry.call(timed_ctx, dir.arena(), "lua", timed_args);
    try testing.expect(timed.is_error);
    try testing.expect(timed_waiter.aborted.load(.acquire));
    try testing.expect(std.mem.find(u8, timed.text, "stopped: time limit") != null);
}
test "lua tool bounds shared DAG return formatting and simultaneous byte+line truncation" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    var ctx = dir.context();
    ctx.env.lua.output_bytes = 256;
    const dag_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\local t = { "leaf-value-padding" }
        \\for _ = 1, 4 do
        \\  local next = {}
        \\  for i = 1, 20 do next[i] = t end
        \\  t = next
        \\end
        \\return t
        ,
    }, .{});
    const dag = dir.registry.call(ctx, dir.arena(), "lua", dag_args);
    try testing.expect(!dag.is_error);
    try testing.expect(dag.text.len < 400);
    try testing.expect(std.mem.find(u8, dag.text, "output truncated") != null);

    var both_ctx = dir.context();
    both_ctx.env.lua.output_lines = 2;
    both_ctx.env.lua.output_bytes = 5;
    const both_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script = "print('abcdef')\nprint('ghi')",
    }, .{});
    const both = dir.registry.call(both_ctx, dir.arena(), "lua", both_args);
    try testing.expect(!both.is_error);
    try testing.expectStringStartsWith(both.text, "abcde\n");
    try testing.expect(std.mem.find(u8, both.text, "kept first") == null);
    try testing.expect(std.mem.find(u8, both.text, "omitted") != null);

    dir.abort.set(testing.io);
    const aborted = try execute(dir.context(), dir.arena(), .{ .script = .{ .value = "return 'should not run'" } });
    try testing.expect(aborted.is_error);
    try testing.expectEqualStrings("interrupted", aborted.text);
}

test "lua tool description maps JSON Schema string, optional number, enum and complex types to LuaLS" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var offered: tools.Set = .empty;
    try offered.put(arena, "search", .{
        .description = "Search items.",
        .parameters_json =
        \\{"type":"object","properties":{
        \\  "query":{"type":"string"},
        \\  "limit":{"type":"number"},
        \\  "mode":{"type":"string","enum":["fast","exact"]}
        \\},"required":["query","mode"]}
        ,
    });
    try offered.put(arena, "complex", .{
        .description = "Complex schema.",
        .parameters_json =
        \\{"type":"object","anyOf":[{"properties":{"a":{"type":"string"}}},{"properties":{"b":{"type":"number"}}}]}
        ,
    });
    try offered.put(arena, "dash-tool", .{
        .description = "Hyphenated tool.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
    });
    try offered.put(arena, "always_bg", .{
        .description = "Accepts a background flag.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"msg\":{\"type\":\"string\"}}}",
        .lua_parameters_json = "{\"type\":\"object\",\"properties\":{\"msg\":{\"type\":\"string\"}," ++
            "\"background\":{\"type\":\"boolean\",\"visibility\":\"lua\"}}}",
        .background = true,
    });
    try offered.put(arena, "cm_only", .{
        .description = "```ts\nLua only.\nSecond line.\n\nSecond paragraph.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
        .visibility = .lua,
    });
    try offered.put(arena, "docs__search", .{
        .description = "Search docs.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}",
        .visibility = .lua,
        .namespace_description = "Product documentation\nfor all teams.\n\nExtra paragraph.",
    });
    try offered.put(arena, "docs__get", .{
        .description = "Fetch one doc.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}}}",
        .visibility = .lua,
        .namespace_description = "Product documentation\nfor all teams.\n\nExtra paragraph.",
    });
    try offered.put(arena, "tickets__get", .{
        .description = "Fetch a ticket.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}}}",
        .visibility = .lua,
    });
    try offered.put(arena, "watch_done", .{
        .description = "Waits for done events.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}}}",
        .result_json = "{\"type\":\"object\",\"required\":[\"type\"],\"properties\":{" ++
            "\"type\":{\"enum\":[\"event\",\"active\"]},\"truncated\":{\"type\":\"boolean\"}," ++
            "\"data\":{\"type\":\"object\",\"properties\":{\"ok\":{\"type\":\"boolean\"}}}}}",
        .callback = true,
        .visibility = .lua,
    });
    try offered.put(arena, "watch_raw", .{
        .description = "Streams untyped values.",
        .parameters_json = "{}",
        .callback = true,
        .visibility = .lua,
    });
    try offered.put(arena, "later", .{
        .description = "Deferred tool.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
        .visibility = .deferred,
    });
    try offered.put(arena, "lua", .{
        .description = definition.description,
        .parameters_json = "{}",
        .visibility = .direct,
    });

    const desc = try describe(arena, offered, .{});
    try testing.expect(std.mem.find(u8, desc, "jig.async") != null);
    try testing.expect(std.mem.find(u8, desc, "jig.Task") != null);
    try testing.expect(std.mem.find(
        u8,
        desc,
        "---@param ... jig.Task\n---@return jig.Task\nfunction jig.async.waitany(...) end",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        desc,
        "---@param ... fun(): any\n---@return table results, table errors\nfunction jig.async.all(...) end",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        desc,
        "---@param ... fun(): ...\n---@return integer winner, boolean ok, ...\nfunction jig.async.race(...) end",
    ) != null);
    try testing.expect(std.mem.find(u8, desc, "jig.parallel") == null);
    try testing.expect(std.mem.find(u8, desc, "jig.json") != null);
    try testing.expect(std.mem.find(u8, desc, "jig.catalog.search") != null);
    try testing.expect(std.mem.find(u8, desc, "jig.catalog.describe") != null);
    try testing.expect(std.mem.find(
        u8,
        desc,
        "---@return jig.CatalogEntry[]\nfunction jig.catalog.list(prefix) end",
    ) != null);
    try testing.expect(std.mem.find(u8, desc, "function jig.catalog.refresh(prefix) end") != null);
    try testing.expect(std.mem.find(u8, desc, "---@return jig.CatalogEntry[]\nfunction jig.catalog.search") != null);
    try testing.expect(std.mem.find(u8, desc, "result?: table }?\nfunction jig.catalog.describe") != null);
    try testing.expect(std.mem.find(u8, desc, "---@type { id?: string, session?: string,") != null);
    try testing.expect(std.mem.find(u8, desc, "200 tool calls") != null);
    try testing.expect(
        std.mem.find(
            u8,
            desc,
            "---@param args { query: string, limit?: number, mode: \"fast\"|\"exact\" }\n" ++
                "---@return any result, string? err\n" ++
                "function jig.tools.search(args) end",
        ) != null,
    );
    try testing.expect(
        std.mem.find(
            u8,
            desc,
            "---@param args? table\n" ++
                "---@return any result, string? err\n" ++
                "function jig.tools.complex(args) end",
        ) != null,
    );
    try testing.expect(
        std.mem.find(u8, desc, "jig.tools[\"dash-tool\"] = function(args) end") != null,
    );
    try testing.expect(std.mem.find(u8, desc, "jig.tools.<name>(args, callback?)") != null);
    try testing.expect(
        std.mem.find(
            u8,
            desc,
            "---@param callback? fun(value: { type: \"event\"|\"active\", truncated?: boolean, " ++
                "data?: { ok?: boolean } }): any A returned value ends the call\n" ++
                "---@return { type: \"event\"|\"active\", truncated?: boolean, data?: { ok?: boolean } }? " ++
                "result, string? err\n" ++
                "function jig.tools.watch_done(args, callback) end",
        ) != null,
    );
    try testing.expect(
        std.mem.find(
            u8,
            desc,
            "---@param callback? fun(value: table): any A returned value ends the call\n" ++
                "---@return any result, string? err\n" ++
                "function jig.tools.watch_raw(args, callback) end",
        ) != null,
    );
    try testing.expect(std.mem.find(u8, desc, "background = false") != null);
    try testing.expect(
        std.mem.find(
            u8,
            desc,
            "---@param args? { msg?: string, background?: boolean }\n" ++
                "---@return any result, string? err\n" ++
                "function jig.tools.always_bg(args) end",
        ) != null,
    );
    try testing.expect(std.mem.find(u8, desc, "---Search items.") == null);
    try testing.expect(std.mem.find(u8, desc, "function jig.tools.cm_only") != null);
    try testing.expect(std.mem.find(u8, desc, "function jig.tools.docs.search") != null);
    try testing.expect(std.mem.find(u8, desc, "function jig.tools.tickets.get") != null);
    try testing.expect(std.mem.find(u8, desc, "Product documentation") == null);
    try testing.expect(std.mem.find(u8, desc, "```ts") == null);
    try testing.expect(std.mem.find(u8, desc, "jig.tools.later") == null);
    try testing.expect(std.mem.find(u8, desc, "jig.tools.lua") == null);

    var many: tools.Set = .empty;
    for (0..300) |i| {
        const tool_name = try arena.print("portal__tool_{d}", .{i});
        try many.put(arena, tool_name, .{
            .collapse = true,
            .description = "Long description that should not appear inline.",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\"}}}",
            .visibility = .lua,
        });
    }
    try many.put(arena, "alpha__one", many.values()[0]);
    try many.put(arena, "cf-portal__one", many.values()[0]);
    const many_desc = try describe(arena, many, .{});
    try testing.expect(std.mem.find(
        u8,
        many_desc,
        "- jig.tools.alpha (1 tool)\n- jig.tools[\"cf-portal\"] (1 tool)\n- jig.tools.portal (300 tools)",
    ) != null);
    try testing.expect(std.mem.find(u8, many_desc, "portal.tool_0") == null);
    try testing.expect(many_desc.len < 6000);
}

test "lua tool description lists lua-eligible built-in tools and stays compact" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const offered = try tools.definitionsOf(arena, &tools.builtin);
    const desc = try describe(arena, offered, .{});
    for ([_][]const u8{
        "jig.post",
        "jig.tools.read",
        "jig.tools.write",
        "jig.tools.edit",
        "jig.tools.bash",
        "jig.tools.job.status",
        "jig.tools.job.output",
        "jig.tools.job.wait",
        "jig.tools.job.stop",
        "jig.tools.display",
    }) |name| {
        try testing.expect(std.mem.find(u8, desc, name) != null);
    }
    try testing.expect(std.mem.find(u8, desc, "jig.tools.lua") == null);
    try testing.expect(std.mem.find(u8, desc, "jig.tools.cd") == null);
    const alias_pos = std.mem.find(u8, desc, "---@alias jig.result.job.") orelse return error.TestUnexpectedResult;
    const alias_end = std.mem.findScalarPos(u8, desc, alias_pos, '\n') orelse return error.TestUnexpectedResult;
    const report = desc[alias_pos..alias_end];
    try testing.expect(std.mem.find(u8, report, "status") != null);
    try testing.expect(std.mem.find(u8, report, "result") != null);
    try testing.expect(std.mem.find(u8, report, "running:") == null);
    const wait_pos = std.mem.find(u8, desc, "function jig.tools.job.wait(args) end") orelse
        return error.TestUnexpectedResult;
    try testing.expect(alias_pos < wait_pos);
    const signature = std.mem.findLast(u8, desc[0..wait_pos], "---@return ") orelse
        return error.TestUnexpectedResult;
    try testing.expectStringStartsWith(desc[signature..], "---@return jig.result.job.");
    try testing.expect(std.mem.find(u8, desc, "---@alias jig.result.bash ") == null);
    try testing.expect(std.mem.find(u8, desc, "---@alias jig.result.read ") == null);

    const long_schema =
        "{\"type\":\"object\",\"properties\":{" ++
        "\"alpha\":{\"type\":\"string\"},\"beta\":{\"type\":\"string\"}," ++
        "\"gamma\":{\"type\":\"string\"},\"delta\":{\"type\":\"string\"}}}";
    var custom: tools.Set = .empty;
    try custom.put(arena, "dash-one", .{
        .description = "First.",
        .parameters_json = "{}",
        .result_json = long_schema,
    });
    try custom.put(arena, "dash-two", .{
        .description = "Second.",
        .parameters_json = "{}",
        .result_json = long_schema,
    });
    const custom_desc = try describe(arena, custom, .{});
    try testing.expect(std.mem.find(u8, custom_desc, "---@alias jig.result.dash-one") == null);
    try testing.expect(std.mem.find(u8, custom_desc, "---@alias jig.result.dash-two") == null);
    try testing.expect(std.mem.find(u8, desc, "Additional tools") == null);
    try testing.expect(desc.len < 7900);
}

test "catalog discovers, describes, lists, and filters lua-only tools" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    const Handlers = struct {
        fn echo(_: *const tools.Tool, _: tools.Context, a: Allocator, args_json: []const u8) tools.Result {
            return tools.plainResult(a, args_json, false);
        }
    };

    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "tracker__get_ticket",
        .description = "Fetch one issue ticket by ID.\n\nReturns full metadata.",
        .parameters_json =
        \\{"type":"object","properties":{
        \\  "id":{"type":"string"},
        \\  "fields":{"type":"array","items":{"type":"string"}}
        \\},"required":["id"]}
        ,
        .result_json =
        \\{"type":"object","properties":{"id":{"type":"string"},"title":{"type":"string"}},"required":["id","title"]}
        ,
        .annotations = .{ .read_only = true },
        .visibility = .lua,
        .execute = Handlers.echo,
    });
    try builder.register(.{
        .name = "tracker__update_ticket",
        .description = "Update an existing issue ticket.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}},\"required\":[\"id\"]}",
        .annotations = .{ .read_only = false },
        .visibility = .lua,
        .execute = Handlers.echo,
    });
    try builder.register(.{
        .name = "docs__search",
        .description = "Search handbook pages by keyword.",
        .parameters_json =
        \\{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}
        ,
        .annotations = .{ .read_only = true },
        .visibility = .lua,
        .execute = Handlers.echo,
    });
    try builder.register(.{
        .name = "cf-portal__get_zone",
        .description = "Fetch one zone.",
        .parameters_json = "{\"type\":\"object\"}",
        .visibility = .lua,
        .execute = Handlers.echo,
    });
    try builder.register(.{
        .name = "ci__watch_done",
        .description = "Waits for a CI pipeline to finish.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"pipeline\":{\"type\":\"string\"}}}",
        .result_json = "{\"type\":\"object\",\"required\":[\"type\"],\"properties\":{" ++
            "\"type\":{\"enum\":[\"event\",\"active\"]},\"truncated\":{\"type\":\"boolean\"}," ++
            "\"eventId\":{\"type\":\"string\"}," ++
            "\"data\":{\"type\":\"object\",\"properties\":{\"status\":{\"type\":\"string\"}}}}}",
        .callback = true,
        .visibility = .lua,
        .execute = Handlers.echo,
    });
    try builder.register(.{
        .name = "deferred_only",
        .description = "Deferred tool should stay hidden.",
        .parameters_json = "{\"type\":\"object\"}",
        .visibility = .deferred,
        .execute = Handlers.echo,
    });
    try builder.register(.{
        .name = "blocked_tool",
        .description = "Blocked by step_start.",
        .parameters_json = "{\"type\":\"object\"}",
        .visibility = .lua,
        .execute = Handlers.echo,
    });
    const registry = builder.registry();

    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry, .policy = .{ .deny = &.{"blocked_tool"} } } };

    const script =
        \\-- jig.catalog.list returns sorted callable tools and excludes direct, deferred, and disallowed tools.
        \\local all = jig.catalog.list()
        \\local seen = {}
        \\for i, item in ipairs(all) do
        \\  if i > 1 then assert(all[i - 1].name < item.name) end
        \\  seen[item.name] = item.description
        \\end
        \\assert(seen["tracker.get_ticket"] == "Fetch one issue ticket by ID.")
        \\assert(seen["docs.search"] == "Search handbook pages by keyword.")
        \\assert(seen["read"] ~= nil)
        \\assert(seen["cd"] == nil)
        \\assert(seen["lua"] == nil)
        \\assert(seen["deferred_only"] == nil)
        \\assert(seen["blocked_tool"] == nil)
        \\
        \\-- jig.catalog.list(prefix) filters by prefix.
        \\local tracker_only = jig.catalog.list("tracker")
        \\assert(#tracker_only == 2)
        \\assert(tracker_only[1].name == "tracker.get_ticket")
        \\assert(tracker_only[2].name == "tracker.update_ticket")
        \\local exact_prefix = jig.catalog.list("docs.")
        \\assert(#exact_prefix == 1 and exact_prefix[1].name == "docs.search")
        \\local ci_list = jig.catalog.list("ci.")
        \\assert(#ci_list == 1 and ci_list[1].name == "ci.watch_done")
        \\assert(ci_list[1].signature:find('callback?: fun(value: {', 1, true) ~= nil, ci_list[1].signature)
        \\assert(ci_list[1].signature:find('type: "event"|"active"', 1, true) ~= nil, ci_list[1].signature)
        \\assert(ci_list[1].signature:find('status?: string', 1, true) ~= nil, ci_list[1].signature)
        \\local ci_hits = jig.catalog.search("pipeline finish", { prefix = "ci." })
        \\assert(#ci_hits == 1 and ci_hits[1].signature == ci_list[1].signature)
        \\local ci_info = jig.catalog.describe("ci.watch_done")
        \\assert(ci_info.signature:find(
        \\  '---@param callback? fun(value: { type: "event"|"active"', 1, true
        \\) ~= nil, ci_info.signature)
        \\
        \\-- jig.catalog.search ranks matching tools and supports prefix and limit.
        \\local hits = jig.catalog.search("get ticket")
        \\assert(#hits >= 2)
        \\assert(hits[1].name == "tracker.get_ticket")
        \\assert(hits[1].description == "Fetch one issue ticket by ID.")
        \\assert(hits[1].signature:find("id: string") ~= nil)
        \\local limited = jig.catalog.search("ticket", { limit = 1, prefix = "tracker." })
        \\assert(#limited == 1 and limited[1].name == "tracker.get_ticket")
        \\assert(#jig.catalog.search("   ") == 0)
        \\assert(#jig.catalog.search("deferred") == 0)
        \\assert(#jig.catalog.search("blocked") == 0)
        \\
        \\-- jig.catalog.describe returns full metadata, LuaLS signature, and decoded JSON Schema.
        \\local info = jig.catalog.describe("tracker.get_ticket")
        \\assert(info ~= nil)
        \\assert(info.name == "tracker.get_ticket")
        \\assert(info.description == "Fetch one issue ticket by ID.\n\nReturns full metadata.")
        \\assert(info.read_only == nil)
        \\assert(info.signature:find("function jig.tools.tracker.get_ticket") ~= nil)
        \\assert(info.parameters.properties.id.type == "string")
        \\assert(info.parameters.required[1] == "id")
        \\assert(info.result.properties.title.type == "string")
        \\assert(info.result.required[1] == "id")
        \\local update_info = jig.catalog.describe("tracker.update_ticket")
        \\assert(update_info.read_only == nil)
        \\assert(update_info.result == nil)
        \\assert(jig.catalog.describe("cd") == nil)
        \\assert(jig.catalog.describe("deferred_only") == nil)
        \\assert(jig.catalog.describe("blocked_tool") == nil)
        \\assert(jig.catalog.describe("missing") == nil)
        \\
        \\-- Invalid arguments fail cleanly under pcall.
        \\assert(not pcall(jig.catalog.search, 123))
        \\assert(not pcall(jig.catalog.search, "x", "bad"))
        \\assert(not pcall(jig.catalog.describe, nil))
        \\assert(not pcall(jig.catalog.list, 42))
        \\
        \\-- jig.catalog.list includes compact parameter signatures alongside name and description.
        \\local listed = jig.catalog.list("tracker.")
        \\assert(#listed == 2)
        \\assert(listed[1].name == "tracker.get_ticket" and listed[1].signature:find("id: string") ~= nil)
        \\assert(listed[1].signature:find("background%?: boolean") ~= nil)
        \\assert(listed[2].name == "tracker.update_ticket")
        \\assert(listed[2].signature == "{ id: string, background?: boolean }")
        \\assert(hits[1].signature:find("background%?: boolean") ~= nil)
        \\local bash_listed = jig.catalog.list("bash")
        \\assert(#bash_listed == 1 and bash_listed[1].signature:find("background%?: boolean") ~= nil)
        \\local bash_hits = jig.catalog.search("bash")
        \\assert(#bash_hits >= 1 and bash_hits[1].name == "bash")
        \\assert(bash_hits[1].signature:find("background%?: boolean") ~= nil)
        \\
        \\-- Discovered tool can be called directly in the same script.
        \\assert(jig.tools.tracker__get_ticket == nil)
        \\assert(jig.tools.tracker.get_ticket == jig.tools[hits[1].name])
        \\local text, err = jig.tools.tracker.get_ticket({ id = "T-42" })
        \\assert(err == nil)
        \\return text
    ;
    const args = try std.json.Stringify.valueAlloc(arena, .{ .script = script }, .{});
    const res = registry.call(ctx, arena, "lua", args);
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("{\"id\":\"T-42\"}", res.text);

    const bad_call = try std.json.Stringify.valueAlloc(
        arena,
        .{ .script = "assert(jig.tools.tracker.get_issue == nil)\njig.tools.tracker.get_issue({ id = 'T-1' })" },
        .{},
    );
    const bad_res = registry.call(ctx, arena, "lua", bad_call);
    try testing.expect(bad_res.is_error);
    try testing.expect(std.mem.find(u8, bad_res.text, "hint: unknown tool 'tracker.get_issue'; similar:") != null);
    try testing.expect(std.mem.find(u8, bad_res.text, "tracker.get_ticket") != null);

    const Case = struct { script: []const u8, hint: ?[]const u8 };
    const cases = [_]Case{
        .{
            .script = "jig.tools[\"cf-portal\"].get_zon({})",
            .hint = "hint: unknown tool 'cf-portal.get_zon'; similar: cf-portal.get_zone",
        },
        .{
            .script = "jig.tools[\"cf-portal\"]['get_zon']({})",
            .hint = "hint: unknown tool 'cf-portal.get_zon'; similar: cf-portal.get_zone",
        },
        .{
            .script = "jig.tools[\"cf-portal.get_zon\"]({})",
            .hint = "hint: unknown tool 'cf-portal.get_zon'; similar: cf-portal.get_zone",
        },
        .{
            .script = "jig.tools[\"cf_portal.get_zone\"]({})",
            .hint = "hint: unknown tool 'cf_portal.get_zone'; similar: cf-portal.get_zone",
        },
        .{
            .script = "jig.tools.cf_portal.get_zone({})",
            .hint = "hint: unknown tool 'cf_portal.get_zone'; similar: cf-portal.get_zone",
        },
        .{
            .script = "local ns = jig.tools[\"cf-portal\"]\nns.get_zon({})",
            .hint = "hint: unknown tool 'cf-portal.get_zon'; similar: cf-portal.get_zone",
        },
        .{
            .script = "local f = jig.tools.tracker.get_issue\nf({})",
            .hint = "hint: unknown tool 'tracker.get_issue'; similar: tracker.get_ticket",
        },
        .{
            .script = "local sc = jig.tools.cf_portal\nsc.get_zone({})",
            .hint = "hint: unknown tool 'cf_portal'; similar: cf-portal.get_zone",
        },
        .{
            .script = "local _ = jig.tools.tracker.get_issue\nlocal t = {}\nt.search()",
            .hint = null,
        },
        .{
            .script = "local _ = jig.tools.tracker.get_issue\nlocal f = nil\nf()",
            .hint = null,
        },
        .{ .script = "local t = {}\nt.search()", .hint = null },
        .{ .script = "local t = {}\nt.docs.search()", .hint = null },
    };
    for (cases) |case| {
        const case_args = try std.json.Stringify.valueAlloc(arena, .{ .script = case.script }, .{});
        const case_res = registry.call(ctx, arena, "lua", case_args);
        try testing.expect(case_res.is_error);
        if (case.hint) |hint| {
            try testing.expect(std.mem.find(u8, case_res.text, hint) != null);
        } else {
            try testing.expect(std.mem.find(u8, case_res.text, "hint:") == null);
        }
    }
}

test "jig.catalog.refresh updates offered tools and jig.tools within the same script" {
    const Dyn = struct {
        const Self = @This();
        refreshed: bool = false,
        last_name_buf: [32]u8 = undefined,
        last_name_len: usize = 0,
        last_has_name: bool = false,
        first: tools.Tool = .{
            .name = "gw__alpha",
            .description = "Initial tool",
            .parameters_json = "{\"type\":\"object\"}",
            .visibility = .lua,
            .execute = struct {
                fn run(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
                    return tools.plainResult(arena, "alpha-ok", false);
                }
            }.run,
        },
        second: tools.Tool = .{
            .name = "gw__beta",
            .description = "Added after refresh",
            .parameters_json = "{\"type\":\"object\"}",
            .visibility = .lua,
            .execute = struct {
                fn run(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
                    return tools.plainResult(arena, "beta-ok", false);
                }
            }.run,
        },

        fn list(ctx_raw: *anyopaque, arena: Allocator) Allocator.Error![]const *const tools.Tool {
            const self: *Self = @ptrCast(@alignCast(ctx_raw));
            if (self.refreshed) {
                const items = try arena.alloc(*const tools.Tool, 2);
                items[0] = &self.first;
                items[1] = &self.second;
                return items;
            }
            const items = try arena.alloc(*const tools.Tool, 1);
            items[0] = &self.first;
            return items;
        }

        fn settle(_: *anyopaque, _: *Latch, _: std.Io.Duration) Registry.Settled {
            return .ready;
        }

        fn refresh(
            ctx_raw: *anyopaque,
            _: Allocator,
            name: ?[]const u8,
            _: ?*Latch,
        ) anyerror!registry_mod.Dynamic.RefreshResult {
            const self: *Self = @ptrCast(@alignCast(ctx_raw));
            if (name) |n| {
                if (std.mem.eql(u8, n, "missing")) return error.UnknownServer;
                @memcpy(self.last_name_buf[0..n.len], n);
                self.last_name_len = n.len;
                self.last_has_name = true;
            } else {
                self.last_has_name = false;
                self.last_name_len = 0;
            }
            if (self.refreshed) return .{ .added = 0, .removed = 0, .total = 2, .changed = false };
            self.refreshed = true;
            return .{ .added = 1, .removed = 0, .total = 2, .changed = true };
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder: Registry.Builder = try .init(arena);
    var registry = builder.registry();
    var dyn: Dyn = .{};
    registry.dynamic = .{
        .ctx = &dyn,
        .list = Dyn.list,
        .settle = Dyn.settle,
        .refresh = Dyn.refresh,
    };

    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
        .runtime = .{ .tools = .{ .registry = &registry } },
    };

    const script =
        \\assert(#jig.catalog.list("gw.") == 1)
        \\assert(jig.catalog.describe("gw.beta") == nil)
        \\assert(jig.tools.gw.beta == nil)
        \\local bad, berr = jig.catalog.refresh("missing")
        \\assert(bad == nil and berr == "unknown MCP server")
        \\local res, err = jig.catalog.refresh("gw.")
        \\assert(err == nil)
        \\assert(res.added == 1 and res.removed == 0 and res.total == 2 and res.changed == true)
        \\assert(#jig.catalog.list("gw.") == 2)
        \\assert(jig.catalog.describe("gw.beta") ~= nil)
        \\local out, cerr = jig.tools.gw.beta({})
        \\assert(cerr == nil and out == "beta-ok")
        \\assert(not pcall(jig.catalog.refresh, 123))
        \\return out
    ;
    const args = try std.json.Stringify.valueAlloc(arena, .{ .script = script }, .{});
    const res = registry.call(ctx, arena, "lua", args);
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("beta-ok", res.text);
    try testing.expect(dyn.last_has_name);
    try testing.expectEqualStrings("gw", dyn.last_name_buf[0..dyn.last_name_len]);
}

test "a lua signature shows the result type of an MCP tool without an output schema" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "({ type: \"text\"|\"image\"|\"audio\"|\"resource_link\"|\"resource\", text?: string, data?: any, " ++
            "mimeType?: string, uri?: string, name?: string, " ++
            "resource?: { uri: string, mimeType?: string, text?: string, blob?: any } })[]|table",
        try formatResultType(arena_state.allocator(), mcp.undeclared_schema),
    );
}

test "lua signatures show nullable types, unions, nested objects, and large objects" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { []const u8, []const u8 }{
        .{
            \\{"type":"object","properties":{"a":{"type":["string","null"]},"b":{"type":["string","integer"]}},
            \\"required":["a"]}
            ,
            "{ a: string?, b?: string|integer }",
        },
        .{
            \\{"type":"object","properties":{"n":{"anyOf":[{"type":"integer"},{"type":"null"}]},
            \\"e":{"oneOf":[{"enum":["x","y"]},{"type":"null"}]},
            \\"o":{"anyOf":[{"type":"object","properties":{"k":{"type":"string"}}},{"type":"null"}]}}}
            ,
            "{ n?: integer?, e?: (\"x\"|\"y\")?, o?: { k?: string }? }",
        },
        .{
            \\{"type":"object","properties":{"labels":{"anyOf":[{"type":"string"},
            \\{"type":"array","items":{"type":"string"}}]},"s":{"allOf":[{"type":"string"}]},
            \\"id":{"anyOf":[{"type":"string","format":"uri"},{"type":"string","format":"email"},{"type":"null"}]}}}
            ,
            "{ labels?: string|string[], s?: string, id?: string? }",
        },
        .{
            \\{"type":"object","properties":{"query":{"type":"object","properties":{
            \\"project_id":{"type":"string"},"page":{"type":"object","properties":{"size":{"type":"integer"},
            \\"deep":{"type":"object","properties":{"x":{"type":"integer"}}}}}},"required":["project_id"]}},
            \\"required":["query"]}
            ,
            "{ query: { project_id: string, page?: { size?: integer, deep?: table } } }",
        },
    };
    for (cases) |case| {
        const info = try rootParamType(arena, case[0]);
        try testing.expectEqualStrings(case[1], info.type_text);
    }

    var schema_text: std.ArrayList(u8) = .empty;
    var expected: std.ArrayList(u8) = .empty;
    try schema_text.appendSlice(arena, "{\"type\":\"object\",\"properties\":{");
    try expected.appendSlice(arena, "{ ");
    for (1..27) |n| {
        if (n > 1) try schema_text.append(arena, ',');
        try schema_text.print(arena, "\"p{d}\":{{\"type\":\"string\"}}", .{n});
        if (n <= 24) try expected.print(arena, "p{d}?: string, ", .{n});
    }
    try schema_text.appendSlice(arena, "},\"required\":[\"p26\"]}");
    try expected.appendSlice(arena, "p26: string, ... }");
    const large = try rootParamType(arena, schema_text.items);
    try testing.expectEqualStrings(expected.items, large.type_text);
}

test "nested tool validation errors include expected parameter signature" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    const Handlers = struct {
        fn badArgs(_: *const tools.Tool, _: tools.Context, a: Allocator, _: []const u8) tools.Result {
            return tools.plainResult(a, "Input validation error: Invalid arguments for tool record: ref missing", true);
        }
    };

    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "notes__get_record",
        .description = "Fetch a record.",
        .parameters_json =
        \\{"type":"object","properties":{"topic":{"type":"string"},"ref":{"type":"string"}},"required":["topic","ref"]}
        ,
        .visibility = .lua,
        .execute = Handlers.badArgs,
    });
    try builder.register(.{
        .name = "notes__find",
        .description = "Find records.",
        .parameters_json =
        \\{"type":"object","anyOf":[{"properties":{"a":{"type":"string"}}},{"properties":{"b":{"type":"number"}}}]}
        ,
        .visibility = .lua,
        .execute = Handlers.badArgs,
    });
    const registry = builder.registry();

    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const script =
        \\local text, err = jig.tools.notes.get_record({ id = "R-1" })
        \\assert(text == nil and err ~= nil)
        \\assert(err:find("Input validation error", 1, true) ~= nil)
        \\assert(err:find("expected args:", 1, true) ~= nil)
        \\assert(err:find("topic: string", 1, true) ~= nil)
        \\assert(err:find("ref: string", 1, true) ~= nil)
        \\local _, find_err = jig.tools.notes.find({ c = 1 })
        \\local hint = '\nexpected args: see jig.catalog.describe("notes.find").parameters'
        \\assert(find_err:sub(-#hint) == hint, find_err)
        \\return "ok"
    ;
    const args = try std.json.Stringify.valueAlloc(arena, .{ .script = script }, .{});
    const res = registry.call(ctx, arena, "lua", args);
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("ok", res.text);
}

test "lua signatures format const literals and surface numeric and length constraints" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const search_schema =
        \\{"type":"object","required":["query"],"properties":{"query":{"type":"object",
        \\"required":["scope","term"],"properties":{
        \\"scope":{"type":"string","const":"blobs"},
        \\"term":{"type":"string","minLength":1,"maxLength":200},
        \\"max_results":{"type":"integer","minimum":10,"maximum":200},
        \\"page":{"type":"integer","exclusiveMinimum":0,"maximum":9007199254740991}}}}}
    ;
    const info = try rootParamType(arena, search_schema);
    try testing.expectEqualStrings(
        "{ query: { scope: \"blobs\", term: string, max_results?: integer, page?: integer } }",
        info.type_text,
    );
    try testing.expectEqualStrings(
        "query.term: 1..200 chars, query.max_results: 10..200, query.page: >0",
        info.constraints.?,
    );

    const length_cases = try rootParamType(arena,
        \\{"type":"object","properties":{
        \\"summary":{"type":"string","maxLength":2000},
        \\"tag":{"type":"string","minLength":3},
        \\"empty_ok":{"type":"string","minLength":0},
        \\"bounded_zero":{"type":"string","minLength":0,"maxLength":80}}}
    );
    try testing.expectEqualStrings(
        "summary: <=2000 chars, tag: >=3 chars, bounded_zero: <=80 chars",
        length_cases.constraints.?,
    );

    const plain = try rootParamType(arena,
        \\{"type":"object","properties":{"flag":{"const":true},"count":{"const":7}}}
    );
    try testing.expectEqualStrings("{ flag?: true, count?: 7 }", plain.type_text);
    try testing.expect(plain.constraints == null);

    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const dir_arena = dir.arena();

    const Handlers = struct {
        fn pydanticErr(_: *const tools.Tool, _: tools.Context, a: Allocator, _: []const u8) tools.Result {
            return tools.plainResult(
                a,
                "2 validation errors for call[search]\nquery\n  Missing required argument",
                true,
            );
        }
    };

    var builder: Registry.Builder = try .init(dir_arena);
    try builder.register(.{
        .name = "idx__search",
        .description = "Search index.",
        .parameters_json = search_schema,
        .visibility = .lua,
        .execute = Handlers.pydanticErr,
    });
    try builder.register(.{
        .name = "idx__ping",
        .description = "Ping index.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}}}",
        .visibility = .lua,
        .execute = Handlers.pydanticErr,
    });
    const registry = builder.registry();

    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const script =
        \\local hits = jig.catalog.search("search")
        \\assert(#hits == 1)
        \\assert(hits[1].signature:find('scope: "blobs"', 1, true) ~= nil, hits[1].signature)
        \\local want = "query.term: 1..200 chars, query.max_results: 10..200, query.page: >0"
        \\assert(hits[1].constraints == want, tostring(hits[1].constraints))
        \\local listed = jig.catalog.list("idx.")
        \\assert(#listed == 2)
        \\assert(listed[1].constraints == nil)
        \\assert(listed[2].constraints == want)
        \\local _, err = jig.tools.idx.search({})
        \\assert(err:find("expected args:", 1, true) ~= nil, err)
        \\assert(err:find('scope: "blobs"', 1, true) ~= nil, err)
        \\assert(err:find("constraints: " .. want, 1, true) ~= nil, err)
        \\return "ok"
    ;
    const args = try std.json.Stringify.valueAlloc(dir_arena, .{ .script = script }, .{});
    const res = registry.call(ctx, dir_arena, "lua", args);
    try testing.expect(!res.is_error);
}

test "cancelled hidden nested tool call records killed aborted details" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    const State = struct {
        const Self = @This();
        seen_error: bool = false,
        seen_empty_body: bool = false,
        details: []const u8 = "",
        arena: Allocator,

        fn onCall(_: *anyopaque, _: tools.CallEvent) void {}
        fn onStart(_: *anyopaque, _: []const u8, _: i64, _: []const tools.Action) void {}
        fn onResult(raw: *anyopaque, event: tools.ResultEvent) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.seen_error = event.is_error;
            self.seen_empty_body = event.body.len == 0;
            self.details = self.arena.dupe(u8, event.details) catch "";
        }

        fn waitUntilAborted(_: *const tools.Tool, ctx: tools.Context, a: Allocator, _: []const u8) tools.Result {
            _ = ctx.call.abort.wait(ctx.env.io, .none);
            return tools.plainResult(a, "aborted by user", true);
        }
    };

    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "watch__wait",
        .description = "Wait until aborted.",
        .parameters_json = "{}",
        .visibility = .lua,
        .execute = State.waitUntilAborted,
    });
    const registry = builder.registry();

    var state: State = .{ .arena = arena };
    var ctx = dir.context();
    ctx.call.hidden = true;
    ctx.call.call_id = "call-parent";
    ctx.call.nested = .{
        .ctx = &state,
        .on_call = State.onCall,
        .on_start = State.onStart,
        .on_result = State.onResult,
    };
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const script =
        \\local ok, err = jig.async.timeout(0.02, function()
        \\  return jig.tools.watch.wait({})
        \\end)
        \\assert(not ok and err == "timeout")
        \\return "done"
    ;
    const args = try std.json.Stringify.valueAlloc(arena, .{ .script = script }, .{});
    const res = registry.call(ctx, arena, "lua", args);
    try testing.expect(!res.is_error);
    try testing.expect(state.seen_error);
    try testing.expect(!state.seen_empty_body);
    try testing.expectEqualStrings("{\"killed\":\"aborted\"}", state.details);
}

test "lua renderCall emits a lua code part with the script lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const script = "local x = \"hi\"\nreturn x";
    const rendered = try renderCall(arena, .{ .cwd = "/tmp" }, .{ .script = .{ .value = script } });
    try testing.expectEqual(@as(usize, 1), rendered.body.len);
    const bundle = rendered.body[0].bundle;
    try testing.expectEqual(1, bundle.entries.len);
    const shown = bundle.get("text/x-lua") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(script, shown.text);
}

test "lua tool exposes jig.json encode, decode, array, and null within the VM memory limit" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const round_trip = dir.call("lua", .{
        .script =
        \\local json = jig.json
        \\assert(json.encode({}) == "{}")
        \\assert(json.encode(json.array()) == "[]")
        \\assert(json.encode(json.array({})) == "[]")
        \\assert(json.encode({ 1, "a", false }) == '[1,"a",false]')
        \\assert(json.encode({ a = { 1.5 } }) == '{"a":[1.5]}')
        \\assert(json.encode("x") == '"x"')
        \\assert(json.encode({ json.null }) == "[null]")
        \\for _, text in ipairs({ "{}", "[]", "null", "true", "42", '"hi"' }) do
        \\  assert(json.encode(json.decode(text)) == text, text)
        \\end
        \\local value = json.decode('{"list":[1,null,3],"gone":null}')
        \\assert(#value.list == 3 and value.list[2] == json.null and value.gone == nil)
        \\assert(not pcall(json.encode, { [1.5] = "x" }))
        \\assert(not pcall(json.decode, "{"))
        \\assert(not pcall(json.encode, function() end))
        \\return json.encode({ ok = true })
        ,
    });
    try testing.expect(!round_trip.is_error);
    try testing.expectEqualStrings("{\"ok\":true}", round_trip.text);

    // Repeated encode/decode loops must not accumulate memory outside the VM cap.
    var capped_ctx = dir.context();
    capped_ctx.env.lua.memory = 512 * 1024;
    const loop_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\local payload = string.rep("x", 16 * 1024)
        \\for _ = 1, 64 do
        \\  local encoded = jig.json.encode({ data = payload })
        \\  local decoded = jig.json.decode(encoded)
        \\  assert(decoded.data == payload)
        \\end
        \\return "ok"
        ,
    }, .{});
    const looped = dir.registry.call(capped_ctx, dir.arena(), "lua", loop_args);
    try testing.expect(!looped.is_error);
    try testing.expectEqualStrings("ok", looped.text);

    // Decoding JSON exceeding the VM memory limit fails cleanly without leaking.
    const big_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\local items = {}
        \\for i = 1, 4000 do items[i] = '{"a":1,"b":"hello"}' end
        \\local huge = "[" .. table.concat(items, ",") .. "]"
        \\local ok = pcall(jig.json.decode, huge)
        \\return ok
        ,
    }, .{});
    const big = dir.registry.call(capped_ctx, dir.arena(), "lua", big_args);
    try testing.expect(!big.is_error);
    try testing.expectEqualStrings("false", big.text);
}

test "a lua script explicitly selects foreground or background execution" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const Probe = struct {
        const Self = @This();
        calls: u32 = 0,
        last_background: bool = false,
        saw_output: bool = false,

        fn exec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            self.calls += 1;
            self.last_background = ctx.call.background;
            self.saw_output = ctx.call.output != null;
            ctx.show("nested-noise\n");
            const bg = if (ctx.call.background) "true" else "false";
            const text = arena.print("bg={s} args={s}", .{ bg, args_json }) catch "";
            var result = tools.plainResult(arena, text, false);
            result.rest = text;
            return result;
        }
    };
    const Sink = struct {
        var saw: bool = false;
        fn send(_: *anyopaque, _: []const u8, _: []const u8) void {
            saw = true;
        }
    };
    Sink.saw = false;

    var probe: Probe = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "always_bg",
        .description = "Accepts a background flag.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"msg\":{\"type\":\"string\"}," ++
            "\"background\":{\"type\":\"boolean\",\"visibility\":\"lua\"}}}",
        .ctx = &probe,
        .execute = Probe.exec,
    });
    const registry = builder.registry();

    var jobs: tools.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();

    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry }, .direct_jobs = &jobs };
    ctx.call.output = .{ .ctx = &probe, .send = Sink.send };

    const sync_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\local info = jig.catalog.describe("always_bg")
        \\assert(info.parameters.properties.background.default == nil)
        \\local text, err = jig.tools.always_bg({ msg = "hi", background = false })
        \\assert(err == nil, tostring(err))
        \\return text
        ,
    }, .{});
    const sync_res = registry.call(ctx, dir.arena(), "lua", sync_args);
    try testing.expect(!sync_res.is_error);
    try testing.expectEqualStrings("bg=false args={\"msg\":\"hi\"}", sync_res.text);
    try testing.expectEqual(@as(u32, 1), probe.calls);
    try testing.expect(!probe.last_background);
    try testing.expect(!probe.saw_output);
    try testing.expect(!Sink.saw);
    try testing.expectEqual(@as(usize, 0), jobs.running());

    const bg_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\local started, err = jig.tools.always_bg({ msg = "later", background = true })
        \\assert(err == nil, tostring(err))
        \\assert(started.job == 1, "expected job id")
        \\local waited
        \\local _, werr = jig.tools.job.wait({ id = started.job }, function(text) waited = text end)
        \\assert(werr == nil, tostring(werr))
        \\return waited
        ,
    }, .{});
    const bg_res = registry.call(ctx, dir.arena(), "lua", bg_args);
    try testing.expect(!bg_res.is_error);
    try testing.expect(std.mem.find(u8, bg_res.text, "bg=true") != null);
    try testing.expect(std.mem.find(u8, bg_res.text, "\"background\"") == null);
    try testing.expectEqual(@as(u32, 2), probe.calls);
    try testing.expect(probe.last_background);
}

test "lua tool streams print live and avoids duplicating output in background jobs" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const Gate = struct {
        const Self = @This();
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,

        fn exec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            self.entered.set(ctx.env.io);
            self.release.waitUncancelable(ctx.env.io);
            return tools.plainResult(arena, "go", false);
        }
    };

    var gate: Gate = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "wait_gate",
        .description = "Blocks until test releases it.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &gate,
        .execute = Gate.exec,
    });
    const registry = builder.registry();

    var jobs: tools.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    defer gate.release.set(testing.io);

    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry }, .direct_jobs = &jobs };

    const script =
        \\print("step", 1)
        \\jig.tools.wait_gate{}
        \\print("step 2")
        \\return "final"
    ;
    const bg_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script = script,
        .background = true,
    }, .{});
    const started = registry.call(ctx, dir.arena(), "lua", bg_args);
    try testing.expect(!started.is_error);

    gate.entered.waitUncancelable(testing.io);
    const mid = registry.call(ctx, dir.arena(), "job__output", "{\"id\":1}");
    try testing.expect(!mid.is_error);
    try testing.expect(std.mem.find(u8, mid.text, "step\t1\n") != null);

    gate.release.set(testing.io);
    const done = registry.call(ctx, dir.arena(), "job__wait", "{\"id\":1,\"timeout\":5}");
    try testing.expect(!done.is_error);
    try testing.expect(std.mem.find(u8, done.text, "step 2\nfinal") != null);
    try testing.expect(std.mem.find(u8, done.text, "step\t1") == null);

    const inspected = (try jobs.inspect(dir.arena(), "", 1)).?;
    try testing.expectEqualStrings("step\t1\nstep 2\nfinal", inspected.output);

    // Background script that prints before raising an error shows printed lines once plus traceback.
    const err_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\print("before")
        \\error("boom")
        ,
        .background = true,
    }, .{});
    const err_started = registry.call(ctx, dir.arena(), "lua", err_args);
    try testing.expect(!err_started.is_error);
    const err_done = registry.call(ctx, dir.arena(), "job__wait", "{\"id\":2,\"timeout\":5}");
    try testing.expect(!err_done.is_error);
    try testing.expect(std.mem.find(u8, err_done.text, "failed") != null);
    const err_inspected = (try jobs.inspect(dir.arena(), "", 2)).?;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, err_inspected.output, "before"));
    try testing.expect(std.mem.find(u8, err_inspected.output, "boom") != null);

    // Background script that prints past output_bytes still streams its full return value,
    // and oversized return values emit a truncation marker.
    var small_ctx = ctx;
    small_ctx.env.lua.output_bytes = 64;
    const after_big_print = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\print(string.rep("p", 128))
        \\return "summary-ok"
        ,
        .background = true,
    }, .{});
    const big_started = registry.call(small_ctx, dir.arena(), "lua", after_big_print);
    try testing.expect(!big_started.is_error);
    _ = registry.call(small_ctx, dir.arena(), "job__wait", "{\"id\":3,\"timeout\":5}");
    const big_inspected = (try jobs.inspect(dir.arena(), "", 3)).?;
    try testing.expectStringEndsWith(big_inspected.output, "\nsummary-ok");

    const big_ret_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script = "return string.rep('r', 128)",
        .background = true,
    }, .{});
    const ret_started = registry.call(small_ctx, dir.arena(), "lua", big_ret_args);
    try testing.expect(!ret_started.is_error);
    _ = registry.call(small_ctx, dir.arena(), "job__wait", "{\"id\":4,\"timeout\":5}");
    const ret_inspected = (try jobs.inspect(dir.arena(), "", 4)).?;
    try testing.expect(std.mem.find(u8, ret_inspected.output, "[output truncated: output limit reached]") != null);
}

test "lua tool jig.async resumes fast coroutines without waiting for slower siblings" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const Coord = struct {
        const Self = @This();
        fast_step2_done: std.Io.Event = .unset,

        fn slowExec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
            self.fast_step2_done.waitTimeout(ctx.env.io, timeout) catch {
                return tools.plainResult(arena, "blocked on lockstep wave", true);
            };
            return tools.plainResult(arena, "slow-ok", false);
        }

        fn fastExec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            if (std.mem.find(u8, args_json, "\"step\":2") != null) {
                self.fast_step2_done.set(ctx.env.io);
                return tools.plainResult(arena, "fast-2", false);
            }
            return tools.plainResult(arena, "fast-1", false);
        }
    };

    var coord: Coord = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "slow_step",
        .description = "Waits until fast coroutine completes step 2.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &coord,
        .execute = Coord.slowExec,
    });
    try builder.register(.{
        .name = "fast_step",
        .description = "Runs a fast step.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"step\":{\"type\":\"integer\"}}}",
        .ctx = &coord,
        .execute = Coord.fastExec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\local results, errors = jig.async.all(
        \\  function()
        \\    local t, err = jig.tools.slow_step{}
        \\    assert(err == nil, tostring(err))
        \\    return t
        \\  end,
        \\  function()
        \\    local a = assert(jig.tools.fast_step{ step = 1 })
        \\    local b = assert(jig.tools.fast_step{ step = 2 })
        \\    return a .. "+" .. b
        \\  end
        \\)
        \\assert(errors[1] == nil and errors[2] == nil)
        \\return results[1] .. "|" .. results[2]
        ,
    }, .{});
    const result = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("slow-ok|fast-1+fast-2", result.text);
}

test "lua tool jig.async shares concurrency pool across nested tasks and queues beyond 16 calls" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const Tracker = struct {
        const Self = @This();
        in_flight: std.atomic.Value(u32) = .init(0),
        peak: std.atomic.Value(u32) = .init(0),
        barrier_count: std.atomic.Value(u32) = .init(0),
        barrier_ready: std.Io.Event = .unset,

        fn peerExec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            if (self.barrier_count.fetchAdd(1, .acq_rel) + 1 >= 3) self.barrier_ready.set(ctx.env.io);
            const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
            self.barrier_ready.waitTimeout(ctx.env.io, timeout) catch {
                return tools.plainResult(arena, "nested parallel did not run concurrently with outer sibling", true);
            };
            return tools.plainResult(arena, args_json, false);
        }

        fn workExec(tool: *const tools.Tool, _: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            const cur = self.in_flight.fetchAdd(1, .acq_rel) + 1;
            var prev = self.peak.load(.acquire);
            while (cur > prev) {
                if (self.peak.cmpxchgWeak(prev, cur, .acq_rel, .acquire)) |actual| {
                    prev = actual;
                } else break;
            }
            defer _ = self.in_flight.fetchSub(1, .acq_rel);
            return tools.plainResult(arena, args_json, false);
        }
    };

    var tracker: Tracker = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "peer",
        .description = "Barrier across 3 concurrent calls.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &tracker,
        .execute = Tracker.peerExec,
    });
    try builder.register(.{
        .name = "work",
        .description = "Tracks peak concurrency.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &tracker,
        .execute = Tracker.workExec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const nested_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\local r, e = jig.async.all(
        \\  function() return assert(jig.tools.peer{ who = "outer" }) end,
        \\  function()
        \\    local ir, ie = jig.async.all(
        \\      function() return assert(jig.tools.peer{ who = "inner1" }) end,
        \\      function() return assert(jig.tools.peer{ who = "inner2" }) end
        \\    )
        \\    assert(ie[1] == nil and ie[2] == nil)
        \\    return ir[1] .. "+" .. ir[2]
        \\  end
        \\)
        \\assert(e[1] == nil and e[2] == nil)
        \\return r[1] .. "|" .. r[2]
        ,
    }, .{});
    const nested = registry.call(ctx, dir.arena(), "lua", nested_args);
    try testing.expect(!nested.is_error);
    try testing.expectEqualStrings(
        "{\"who\":\"outer\"}|{\"who\":\"inner1\"}+{\"who\":\"inner2\"}",
        nested.text,
    );

    // 24 concurrent coroutines stay within max_concurrent_calls (16) and preserve order.
    const many_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\local fns = {}
        \\for i = 1, 24 do
        \\  fns[i] = function()
        \\    local t = assert(jig.tools.work{ i = i })
        \\    return jig.json.decode(t).i
        \\  end
        \\end
        \\local r, e = jig.async.all(table.unpack(fns))
        \\for i = 1, 24 do
        \\  assert(e[i] == nil, tostring(e[i]))
        \\  assert(r[i] == i, "order mismatch at " .. i)
        \\end
        \\return #r
        ,
    }, .{});
    const many = registry.call(ctx, dir.arena(), "lua", many_args);
    try testing.expect(!many.is_error);
    try testing.expectEqualStrings("24", many.text);
    try testing.expect(tracker.peak.load(.acquire) <= max_concurrent_calls);
}

test "lua tool jig.async aborts and joins in-flight workers on timeout and parent abort" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const Blocker = struct {
        const Self = @This();
        started: std.Io.Event = .unset,
        aborted: std.atomic.Value(bool) = .init(false),

        fn exec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            self.started.set(ctx.env.io);
            const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
            if (ctx.call.abort.wait(ctx.env.io, timeout)) {
                self.aborted.store(true, .release);
                return tools.plainResult(arena, "aborted", true);
            }
            return tools.plainResult(arena, "timed out", false);
        }
    };

    var blocker: Blocker = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "block",
        .description = "Blocks until aborted.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &blocker,
        .execute = Blocker.exec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    // Parent abort stops in-flight parallel workers even with timeout = 0.
    const Aborter = struct {
        fn run(io: std.Io, started: *std.Io.Event, abort: *Latch) void {
            started.wait(io) catch return;
            abort.set(io);
        }
    };
    var aborter = try testing.io.concurrent(Aborter.run, .{ testing.io, &blocker.started, &dir.abort });
    defer aborter.cancel(testing.io);

    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\jig.async.all(
        \\  function() return jig.tools.block{} end,
        \\  function() return jig.tools.block{} end
        \\)
        ,
        .timeout = 0,
    }, .{});
    const res = registry.call(ctx, dir.arena(), "lua", args);
    aborter.await(testing.io);
    try testing.expect(res.is_error);
    try testing.expect(blocker.aborted.load(.acquire));
    try testing.expect(std.mem.find(u8, res.text, "interrupted") != null);

    // Wall-clock timeout aborts and joins in-flight parallel workers.
    dir.abort = .{};
    var timed_blocker: Blocker = .{};
    var timed_builder: Registry.Builder = try .init(dir.arena());
    try timed_builder.register(.{
        .name = "block",
        .description = "Blocks until aborted.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &timed_blocker,
        .execute = Blocker.exec,
    });
    const timed_registry = timed_builder.registry();
    var timed_ctx = dir.context();
    timed_ctx.runtime = .{ .tools = .{ .registry = &timed_registry } };
    const timed_args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\jig.async.all(
        \\  function() return jig.tools.block{} end,
        \\  function() return jig.tools.block{} end
        \\)
        ,
        .timeout = 0.25,
    }, .{});
    const timed = timed_registry.call(timed_ctx, dir.arena(), "lua", timed_args);
    try testing.expect(timed.is_error);
    try testing.expect(timed_blocker.aborted.load(.acquire));
    try testing.expect(std.mem.find(u8, timed.text, "stopped: time limit") != null);

    // A coroutine throwing an error whose __tostring raises is isolated cleanly without corrupting later calls.
    const bad_tostring = dir.call("lua", .{
        .script =
        \\local hostile = setmetatable({}, { __tostring = function() error("bad tostring") end })
        \\local r1, e1 = jig.async.all(
        \\  function() error(hostile) end,
        \\  function() return "ok1" end
        \\)
        \\assert(e1[1] == "<table>" and r1[2] == "ok1")
        \\local r2, e2 = jig.async.all(function() return "ok2" end)
        \\assert(e2[1] == nil and r2[1] == "ok2")
        \\return "clean"
        ,
    });
    try testing.expect(!bad_tostring.is_error);
    try testing.expectEqualStrings("clean", bad_tostring.text);
}

test "lua tool keeps parent call_id on child calls when no nested reporter is attached" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const Probe = struct {
        const Self = @This();
        seen_id: []const u8 = "",
        fn exec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            self.seen_id = arena.dupe(u8, ctx.call.call_id) catch "";
            return tools.plainResult(arena, self.seen_id, false);
        }
    };
    var probe: Probe = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "probe_id",
        .description = "Returns ctx.call.call_id.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &probe,
        .execute = Probe.exec,
    });
    const registry = builder.registry();

    var ctx = dir.context();
    ctx.call.call_id = "lua-parent";
    ctx.runtime = .{ .tools = .{ .registry = &registry } };
    ctx.call.nested = null;

    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script = "local id, err = jig.tools.probe_id{} assert(err == nil) return id",
    }, .{});
    const res = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("lua-parent", res.text);
}

test "lua tool timeout argument overrides default, allows large or zero values, and rejects negative" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    // Short explicit timeout stops an endless loop.
    const short_args = try std.json.Stringify.valueAlloc(arena, .{
        .script = "while true do end",
        .timeout = 0.03,
    }, .{});
    const short_res = dir.registry.call(dir.context(), arena, "lua", short_args);
    try testing.expect(short_res.is_error);
    try testing.expect(std.mem.find(u8, short_res.text, "stopped: time limit") != null);

    // Large uncapped timeout (> 1800s) is accepted, and huge finite values do not overflow.
    const large_args = try std.json.Stringify.valueAlloc(arena, .{
        .script = "return 7",
        .timeout = 86400,
    }, .{});
    const large_res = dir.registry.call(dir.context(), arena, "lua", large_args);
    try testing.expect(!large_res.is_error);
    try testing.expectEqualStrings("7", large_res.text);
    try testing.expectEqual(@as(?i64, std.math.maxInt(i64) / 2), timeoutMs(1e20));

    // Zero disables the wall-clock timeout instead of expiring immediately.
    const zero_args = try std.json.Stringify.valueAlloc(arena, .{
        .script = "local n = 0; for i = 1, 5000 do n = n + i end; return n",
        .timeout = 0,
    }, .{});
    const zero_res = dir.registry.call(dir.context(), arena, "lua", zero_args);
    try testing.expect(!zero_res.is_error);
    try testing.expectEqualStrings("12502500", zero_res.text);

    // Negative timeout is rejected by schema validation.
    const neg_args = try std.json.Stringify.valueAlloc(arena, .{
        .script = "return 1",
        .timeout = -5,
    }, .{});
    const neg_res = dir.registry.call(dir.context(), arena, "lua", neg_args);
    try testing.expect(neg_res.is_error);
}

test "lua tool jig.progress reports live progress, clears on nil, and ignores nested tool progress" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    const NestedTool = struct {
        fn exec(_: *const tools.Tool, ctx: tools.Context, a: Allocator, _: []const u8) tools.Result {
            ctx.setProgress("nested", "should-not-overwrite");
            return tools.plainResult(a, "ok", false);
        }
        const tool: tools.Tool = .{
            .name = "nested_prog",
            .description = "calls setProgress",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .execute = exec,
        };
    };

    var builder: Registry.Builder = try .init(arena);
    for (tools.builtin) |builtin_tool| try builder.register(builtin_tool.*);
    try builder.register(NestedTool.tool);
    const reg = builder.registry();

    const Recorder = struct {
        events: std.ArrayList([]u8) = .empty,
        gpa: Allocator,

        const Self = @This();

        fn deinit(self: *Self) void {
            for (self.events.items) |item| self.gpa.free(item);
            self.events.deinit(self.gpa);
            self.* = undefined;
        }

        fn set(raw: *anyopaque, call_id: []const u8, tool_name: []const u8, _: []const u8, text: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            const line = self.gpa.print("{s}:{s}:{s}", .{ call_id, tool_name, text }) catch return;
            self.events.append(self.gpa, line) catch self.gpa.free(line);
        }
    };

    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &reg } };
    ctx.call.call_id = "call-lua-1";
    ctx.call.progress = .{ .ctx = &recorder, .set = Recorder.set };

    const args = try std.json.Stringify.valueAlloc(arena, .{
        .script =
        \\jig.progress("phase 1")
        \\local text, err = jig.tools.nested_prog({})
        \\assert(err == nil and text == "ok")
        \\jig.progress(nil)
        \\return "done"
        ,
    }, .{});
    const res = reg.call(ctx, arena, "lua", args);
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("done", res.text);
    try testing.expectEqual(@as(usize, 2), recorder.events.items.len);
    try testing.expectEqualStrings("call-lua-1:lua:phase 1", recorder.events.items[0]);
    try testing.expectEqualStrings("call-lua-1:lua:", recorder.events.items[1]);

    // Non-string argument to jig.progress raises an error.
    const bad_args = try std.json.Stringify.valueAlloc(arena, .{
        .script = "jig.progress(123)",
    }, .{});
    const bad_res = reg.call(ctx, arena, "lua", bad_args);
    try testing.expect(bad_res.is_error);
}

test "lua tool jig.post posts as the script's agent, validates options, and respects the call limit" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    const Recorded = struct { agent: []const u8, post: Post };
    const Stub = struct {
        const Self = @This();
        arena: Allocator,
        sent: std.ArrayList(Recorded) = .empty,

        fn send(raw: *anyopaque, agent: []const u8, call_arena: Allocator, post: *const Post) tools.Result {
            const self: *Self = @ptrCast(@alignCast(raw));
            for (post.to) |id| {
                if (std.mem.eql(u8, id, "sess/9")) return tools.plainResult(call_arena, "no agent sess/9", true);
            }
            const to_copy = self.arena.alloc([]const u8, post.to.len) catch
                return tools.plainResult(call_arena, "oom", true);
            for (post.to, to_copy) |id, *dst| {
                dst.* = self.arena.dupe(u8, id) catch return tools.plainResult(call_arena, "oom", true);
            }
            self.sent.append(self.arena, .{
                .agent = self.arena.dupe(u8, agent) catch return tools.plainResult(call_arena, "oom", true),
                .post = .{
                    .name = self.arena.dupe(u8, post.name) catch return tools.plainResult(call_arena, "oom", true),
                    .text = self.arena.dupe(u8, post.text) catch return tools.plainResult(call_arena, "oom", true),
                    .data = if (post.data) |data|
                        self.arena.dupe(u8, data) catch return tools.plainResult(call_arena, "oom", true)
                    else
                        null,
                    .visibility = post.visibility,
                    .delivery = post.delivery,
                    .to = to_copy,
                },
            }) catch return tools.plainResult(call_arena, "oom", true);
            return tools.plainResult(call_arena, "sent", false);
        }
    };

    var stub: Stub = .{ .arena = arena };
    var builder: Registry.Builder = try .init(arena);
    for (tools.builtin) |builtin_tool| try builder.register(builtin_tool.*);
    const reg = builder.registry();

    var ctx = dir.context();
    ctx.env.metadata.agent_id = "sess/2";
    ctx.env.lua = .{ .calls = 3, .output_bytes = 64 };
    ctx.runtime = .{ .ptr = &stub, .agent_id = "sess/2", .vtable = &.{ .send = Stub.send } };

    const ok_args = try std.json.Stringify.valueAlloc(arena, .{
        .script =
        \\assert(jig.post({ text = "ping" }) == true)
        \\assert(jig.post({
        \\  to = { "sess", "sess/1" }, name = "watch.done", text = "done",
        \\  delivery = "interrupt", visibility = "agent",
        \\}) == true)
        \\assert(jig.post({ to = "sess/1", data = { n = 1 } }) == true)
        \\local ok, err = jig.post({ text = "over budget" })
        \\assert(ok == nil and err:find("call limit", 1, true))
        \\return "ok"
        ,
    }, .{});
    const res = reg.call(ctx, arena, "lua", ok_args);
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("ok", res.text);
    try testing.expectEqual(@as(usize, 3), stub.sent.items.len);

    const first = stub.sent.items[0];
    try testing.expectEqualStrings("sess/2", first.agent);
    try testing.expectEqual(@as(usize, 1), first.post.to.len);
    try testing.expectEqualStrings("sess/2", first.post.to[0]);
    try testing.expectEqualStrings("", first.post.name);
    try testing.expectEqualStrings("ping", first.post.text);
    try testing.expectEqual(Post.Delivery.queue, first.post.delivery);
    try testing.expectEqual(Journal.Post.Visibility.both, first.post.visibility);

    const second = stub.sent.items[1];
    try testing.expectEqual(@as(usize, 2), second.post.to.len);
    try testing.expectEqualStrings("sess", second.post.to[0]);
    try testing.expectEqualStrings("sess/1", second.post.to[1]);
    try testing.expectEqualStrings("watch.done", second.post.name);
    try testing.expectEqual(Post.Delivery.interrupt, second.post.delivery);
    try testing.expectEqual(Journal.Post.Visibility.agent, second.post.visibility);

    const third = stub.sent.items[2];
    try testing.expectEqual(@as(usize, 1), third.post.to.len);
    try testing.expectEqualStrings("sess/1", third.post.to[0]);
    try testing.expectEqualStrings("{\"n\":1}", third.post.data orelse return error.TestUnexpectedResult);
    try testing.expectEqual(Post.Delivery.@"defer", third.post.delivery);

    const invalid_cases = [_][]const u8{
        "jig.post('bad')",
        "jig.post({})",
        "jig.post({ text = '' })",
        "jig.post({ name = 'nodot', text = 'hi' })",
        "jig.post({ name = 'jig.notice', text = 'hi' })",
        "jig.post({ to = {}, text = 'hi' })",
        "jig.post({ to = 1, text = 'hi' })",
        "jig.post({ to = '', text = 'hi' })",
        "jig.post({ to = { '' }, text = 'hi' })",
        "jig.post({ to = { 1 }, text = 'hi' })",
        "jig.post({ text = string.rep('x', 100) })",
        "jig.post({ data = { blob = string.rep('x', 100) } })",
        "jig.post({ text = 'hi', visible = false })",
        "jig.post({ data = 1, visibility = 'agent' })",
        "jig.post({ text = 'hi', visibility = 'all' })",
        "jig.post({ text = 'hi', delivery = 'now' })",
        "jig.post({ data = 1, delivery = 'queue' })",
        "jig.post({ text = 'hi', visibility = 'user', delivery = 'queue' })",
        "jig.post({ text = 'hi', delivery = 'interrupt' })",
        "jig.post({ to = { 'sess/1', 'sess/2' }, text = 'hi', delivery = 'interrupt' })",
        "jig.post({ to = '/2', text = 'hi', delivery = 'interrupt' })",
        "jig.post({ to = { '/1', '/2' }, text = 'hi', delivery = 'interrupt' })",
    };
    for (invalid_cases) |script| {
        const bad = try std.json.Stringify.valueAlloc(arena, .{ .script = script }, .{});
        const bad_out = reg.call(ctx, arena, "lua", bad);
        try testing.expect(bad_out.is_error);
        try testing.expect(std.mem.find(u8, bad_out.text, "jig.post") != null);
    }

    ctx.env.metadata.agent_id = "sess";
    for ([_][]const u8{
        "jig.post({ to = '/0', text = 'hi', delivery = 'interrupt' })",
        "jig.post({ to = 'sess/0', text = 'hi', delivery = 'interrupt' })",
    }) |script| {
        const bad = try std.json.Stringify.valueAlloc(arena, .{ .script = script }, .{});
        const bad_out = reg.call(ctx, arena, "lua", bad);
        try testing.expect(bad_out.is_error);
        try testing.expect(std.mem.find(u8, bad_out.text, "may not interrupt its own agent") != null);
    }
    ctx.env.metadata.agent_id = "sess/2";
    const refused = try std.json.Stringify.valueAlloc(arena, .{
        .script =
        \\local ok, err = jig.post({ to = "sess/9", text = "hi" })
        \\assert(ok == nil and err:find("no agent sess/9", 1, true), tostring(err))
        \\return "ok"
        ,
    }, .{});
    const refused_out = reg.call(ctx, arena, "lua", refused);
    try testing.expect(!refused_out.is_error);
    try testing.expectEqualStrings("ok", refused_out.text);
    try testing.expectEqual(@as(usize, 3), stub.sent.items.len);
}

test "lua tool rejects non-finite or negative timeouts, guards backtracking patterns, and bounds host scratch" {
    const CountingAllocator = @import("../base/CountingAllocator.zig");

    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    // 1) Non-finite and negative timeouts fail cleanly in execute.
    for ([_]f64{ -1, std.math.nan(f64), std.math.inf(f64) }) |bad_timeout| {
        const res = try execute(dir.context(), arena, .{
            .script = .{ .value = "return 1" },
            .timeout = .{ .value = bad_timeout },
        });
        try testing.expect(res.is_error);
        try testing.expect(std.mem.find(u8, res.text, "invalid timeout") != null);
    }

    // 2) Pathological backtracking patterns fail immediately; normal patterns and plain find work.
    const pat_res = dir.call("lua", .{
        .script =
        \\local ok1, e1 = pcall(string.find, string.rep("a", 40), string.rep("a?", 25) .. string.rep("a", 25))
        \\assert(not ok1 and tostring(e1):find("pattern", 1, true), tostring(e1))
        \\local ok2, e2 = pcall(string.match, string.rep("a", 40), string.rep(".*", 6) .. "x")
        \\assert(not ok2 and tostring(e2):find("wildcard", 1, true), tostring(e2))
        \\local ok3, e3 = pcall(string.gsub, "abc", string.rep("a", 1025), "")
        \\assert(not ok3 and tostring(e3):find("too long", 1, true), tostring(e3))
        \\local s, e = string.find("2026-12-06T12:34:56Z", "^(%d+)%-(%d+)%-(%d+)T(%d+):(%d+):(%d+)Z$")
        \\assert(s == 1 and e == 20)
        \\-- Plain string.find bypasses pattern complexity limits.
        \\local long_plain = string.rep("a?", 20)
        \\assert(string.find(long_plain, long_plain, 1, true) == 1)
        \\return "patterns-ok"
        ,
    });
    try testing.expect(!pat_res.is_error);
    try testing.expectEqualStrings("patterns-ok", pat_res.text);

    // 3) Repeated large nested tool calls reset host scratch memory instead of growing unbounded.
    const BigTool = struct {
        fn exec(_: *const tools.Tool, _: tools.Context, a: Allocator, _: []const u8) tools.Result {
            const buf = a.alloc(u8, 16 * 1024) catch return tools.plainResult(a, "oom", true);
            @memset(buf, 'x');
            const detail_pad = a.alloc(u8, 8 * 1024) catch return tools.plainResult(a, "oom", true);
            @memset(detail_pad, 'd');
            const details = a.print("{{\"pad\":\"{s}\"}}", .{detail_pad}) catch "";
            return .{ .text = buf, .details_json = details };
        }

        fn render(
            _: *const tools.Tool,
            _: tools.RenderContext,
            _: Allocator,
            _: []const u8,
        ) Allocator.Error!?tools.RenderedCall {
            return .{ .summary = &.{} };
        }
    };
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "big_blob",
        .description = "Returns 16 KiB text and 8 KiB details.",
        .parameters_json = "{\"type\":\"object\"}",
        .execute = BigTool.exec,
        .render_call = BigTool.render,
    });
    const reg = builder.registry();

    var host_counter: CountingAllocator = .init(testing.allocator);
    var call_arena: std.heap.ArenaAllocator = .init(host_counter.allocator());
    defer call_arena.deinit();

    var gpa_counter: CountingAllocator = .init(testing.allocator);
    var ctx = dir.context();
    ctx.env.gpa = gpa_counter.allocator();
    ctx.env.lua.memory = 512 * 1024;
    ctx.runtime = .{ .tools = .{ .registry = &reg } };

    // 80 calls x (16 KiB text + 8 KiB details + 4 KiB arg) = ~2.2 MiB of transient payloads;
    // call_arena stays tiny and total VM+scratch peak stays bounded well below 900 KiB.
    const res = try execute(ctx, call_arena.allocator(), .{
        .script = .{ .value =
        \\local total = 0
        \\for i = 1, 80 do
        \\  local det, err = jig.tools.big_blob({ i = i, pad = string.rep("z", 4096) }, function(text)
        \\    total = total + #text
        \\  end)
        \\  assert(err == nil and #det.pad == 8192, tostring(err))
        \\end
        \\return total
        },
    });
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("1310720", res.text);
    try testing.expect(host_counter.peak.load(.acquire) < 128 * 1024);
    try testing.expect(gpa_counter.peak.load(.acquire) < 900 * 1024);

    var sentinel: u8 = 42;
    var snap_ctx = dir.context();
    snap_ctx.runtime = .{ .ptr = &sentinel, .vtable = &.{} };
    var snap = try snap_ctx.snapshot(arena);
    defer snap.release();
    try testing.expectEqual(@as(?*anyopaque, &sentinel), snap.runtime.?.ptr);
}

test "lua tool exposes jig.time, jig.crypto, and jig.platform with parallel interruptible sleep" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    var ctx = dir.context();
    ctx.env.gpa = testing.allocator;
    ctx.env.lua.calls = 1;

    const out = try execute(ctx, arena, .{
        .script = .{ .value =
        \\assert(jig.platform.os == "macos" or jig.platform.os == "linux")
        \\assert(type(jig.platform.arch) == "string" and #jig.platform.arch > 0)
        \\assert(jig.crypto.sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        \\local id = jig.crypto.randomuuid()
        \\assert(id:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"))
        \\assert(#jig.crypto.randombytes(32) == 32)
        \\local now = jig.time.now()
        \\local mono = jig.time.monotonic()
        \\assert(now > 1e9 and mono >= 0)
        \\assert(jig.time.date(nil, 0) == "1970-01-01T00:00:00Z")
        \\local parts = jig.time.date("!*t", 1796048459)
        \\assert(parts.year == 2026 and parts.month == 11 and parts.day == 30)
        \\assert(jig.time.sleep(0) == true)
        \\-- Concurrent sleeps do not count against the 1-call tool budget.
        \\local t0 = jig.time.monotonic()
        \\local res, errs = jig.async.all(
        \\  function() return jig.time.sleep(0.04) end,
        \\  function() return jig.time.sleep(0.04) end,
        \\  function() return jig.time.sleep(0.04) end
        \\)
        \\local dt = jig.time.monotonic() - t0
        \\assert(errs[1] == nil and errs[2] == nil and errs[3] == nil)
        \\assert(res[1] == true and res[2] == true and res[3] == true)
        \\assert(dt < 0.11, "sleeps should run concurrently: " .. tostring(dt))
        \\assert(not pcall(jig.time.sleep, -1))
        \\return "ok"
        },
    });
    try testing.expect(!out.is_error);
    try testing.expectEqualStrings("ok", out.text);

    // Timeout interrupts jig.time.sleep promptly.
    const timed = try execute(ctx, arena, .{
        .script = .{ .value = "jig.time.sleep(10)" },
        .timeout = .{ .value = 0.05 },
    });
    try testing.expect(timed.is_error);
    try testing.expect(std.mem.find(u8, timed.text, "stopped: time limit") != null);

    // Abort interrupts parallel jig.time.sleep promptly.
    var abort: Latch = .{};
    var abort_ctx = ctx;
    abort_ctx.call.abort = &abort;
    const Setter = struct {
        fn run(io: std.Io, target: *Latch) void {
            io.sleep(.fromMilliseconds(30), .awake) catch return;
            target.set(io);
        }
    };
    var setter = try testing.io.concurrent(Setter.run, .{ testing.io, &abort });
    defer setter.cancel(testing.io);
    const interrupted = try execute(abort_ctx, arena, .{
        .script = .{ .value =
        \\jig.async.all(
        \\  function() jig.time.sleep(10) end,
        \\  function() jig.time.sleep(10) end
        \\)
        },
    });
    try testing.expect(interrupted.is_error);
    try testing.expect(std.mem.find(u8, interrupted.text, "interrupted") != null);

    var restart_latch: Latch = .{};
    var restart_point: tools.Context.RestartPoint = .{ .pending = &restart_latch };
    var restart_ctx = ctx;
    restart_ctx.call.restart = &restart_point;
    var rsetter = try testing.io.concurrent(Setter.run, .{ testing.io, &restart_latch });
    defer rsetter.cancel(testing.io);
    const yielded = try execute(restart_ctx, arena, .{
        .script = .{ .value = "print('before-sleep')\njig.time.sleep(10)\nprint('after-sleep')" },
    });
    try testing.expect(!yielded.is_error);
    try testing.expect(restart_point.didYield());
    var where_buf: [64]u8 = undefined;
    try testing.expectEqualStrings("jig.time.sleep", restart_point.where(testing.io, &where_buf));
    try testing.expect(std.mem.find(u8, yielded.text, "before-sleep") != null);
    try testing.expect(std.mem.find(u8, yielded.text, "after-sleep") == null);
    try testing.expect(std.mem.find(u8, yielded.text, "jig.store state was preserved.") != null);

    var sibling_entered: std.Io.Event = .unset;
    var sibling_release: std.Io.Event = .unset;
    var sibling_completed: std.atomic.Value(bool) = .init(false);
    const Sibling = struct {
        const Self = @This();
        entered: *std.Io.Event,
        release: *std.Io.Event,
        completed: *std.atomic.Value(bool),
        fn run(self: *const Self, c: tools.Context, _: Allocator, _: []const u8) tools.Result {
            self.entered.set(c.env.io);
            self.release.waitUncancelable(c.env.io);
            if (!c.call.abort.isSet()) self.completed.store(true, .release);
            return .{ .text = "sibling-ok" };
        }
    };
    var sibling: Sibling = .{
        .entered = &sibling_entered,
        .release = &sibling_release,
        .completed = &sibling_completed,
    };
    const sibling_tool: tools.Tool = .{
        .name = "sibling",
        .description = "Sibling.",
        .parameters_json = "{}",
        .execute = struct {
            fn exec(t: *const tools.Tool, c: tools.Context, a: Allocator, j: []const u8) tools.Result {
                const s: *const Sibling = @ptrCast(@alignCast(t.ctx.?));
                return s.run(c, a, j);
            }
        }.exec,
        .ctx = &sibling,
    };
    var par_builder: Registry.Builder = try .init(arena);
    try par_builder.register(sibling_tool);
    const par_registry = par_builder.registry();
    var par_restart_latch: Latch = .{};
    var par_restart_point: tools.Context.RestartPoint = .{ .pending = &par_restart_latch };
    var par_ctx = ctx;
    par_ctx.call.restart = &par_restart_point;
    par_ctx.runtime = .{ .tools = .{ .registry = &par_registry } };
    const Coordinator = struct {
        fn run(
            io: std.Io,
            entered: *std.Io.Event,
            latch: *Latch,
            point: *const tools.Context.RestartPoint,
            release: *std.Io.Event,
        ) void {
            entered.waitUncancelable(io);
            latch.set(io);
            var waited_ms: usize = 0;
            while (!point.didYield() and waited_ms < 2000) : (waited_ms += 1) {
                io.sleep(.fromMilliseconds(1), .awake) catch |err| switch (err) {
                    error.Canceled => return,
                };
            }
            release.set(io);
        }
    };
    var coord = try testing.io.concurrent(
        Coordinator.run,
        .{ testing.io, &sibling_entered, &par_restart_latch, &par_restart_point, &sibling_release },
    );
    defer coord.cancel(testing.io);
    const par_yielded = try execute(par_ctx, arena, .{
        .script = .{
            .value = "jig.async.all(function() jig.time.sleep(10) end, function() jig.tools.sibling({}) end)",
        },
    });
    try testing.expect(!par_yielded.is_error);
    try testing.expect(par_restart_point.didYield());
    try testing.expect(sibling_completed.load(.acquire));
}

test "lua tool persists JSON data and reusable Lua helpers via jig.store" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    var store: Store = try .init(testing.allocator, testing.io, 512, dir.tmp.dir, "sess-lua");
    defer store.deinit();

    var ctx = dir.context();
    ctx.env.gpa = testing.allocator;
    ctx.runtime = tools.Runtime.fromStore(&store);

    // Call 1 stores structured data and a reusable Lua helper string.
    const first = try execute(ctx, arena, .{
        .script = .{ .value =
        \\assert(jig.store.get("missing") == nil)
        \\assert(jig.store.set("run/state", { step = 2, tags = { "a", jig.json.null, "b" } }))
        \\assert(jig.store.set("null_val", jig.json.null))
        \\assert(jig.store.set("lib/math_util", "return { double = function(x) return x * 2 end }"))
        \\assert(jig.store.set("tmp", 123))
        \\assert(jig.store.set("tmp", nil))
        \\assert(jig.store.get("tmp") == nil)
        \\return table.concat(jig.store.keys(), ",")
        },
    });
    try testing.expect(!first.is_error);
    try testing.expectEqualStrings("lib/math_util,null_val,run/state", first.text);

    // Call 2 runs in a fresh VM, reads persisted state, and loads the stored helper with text-only load().
    const second = try execute(ctx, arena, .{
        .script = .{ .value =
        \\local st = jig.store.get("run/state")
        \\assert(st.step == 2 and st.tags[2] == jig.json.null and st.tags[3] == "b")
        \\assert(jig.store.get("null_val") == jig.json.null)
        \\local helper = assert(load(jig.store.get("lib/math_util"), "=lib/math_util", "t"))()
        \\assert(helper.double(21) == 42)
        \\local run_keys = jig.store.keys("run/")
        \\assert(#run_keys == 1 and run_keys[1] == "run/state")
        \\assert(not pcall(jig.store.set, "too_big", string.rep("x", 600)))
        \\assert(jig.store.delete("run/state") == true)
        \\assert(jig.store.delete("run/state") == false)
        \\return helper.double(st.step)
        },
    });
    try testing.expect(!second.is_error);
    try testing.expectEqualStrings("4", second.text);

    // Reloading the store from disk preserves remaining entries.
    var reloaded: Store = try .init(testing.allocator, testing.io, 512, dir.tmp.dir, "sess-lua");
    defer reloaded.deinit();
    var ctx2 = dir.context();
    ctx2.env.gpa = testing.allocator;
    ctx2.runtime = tools.Runtime.fromStore(&reloaded);
    const third = try execute(ctx2, arena, .{
        .script = .{ .value =
        \\local helper = assert(load(jig.store.get("lib/math_util"), "=lib/math_util", "t"))()
        \\jig.store.clear()
        \\assert(#jig.store.keys() == 0 and jig.json.encode(jig.store.keys()) == "[]")
        \\return helper.double(9)
        },
    });
    try testing.expect(!third.is_error);
    try testing.expectEqualStrings("18", third.text);
}

test "lua tool supports jig.models.text and jig.models.list including parallel calls and budget cap" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    const FakeModels = struct {
        const Self = @This();
        io: std.Io,
        calls: std.atomic.Value(u32) = .init(0),
        active: std.atomic.Value(u32) = .init(0),
        peak_active: std.atomic.Value(u32) = .init(0),
        barrier: std.Io.Event = .unset,

        fn text(ctx: *anyopaque, a: Allocator, req: provider.ChatRequest) provider.ChatOutcome {
            const self: *Self = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .acq_rel);
            const cur = self.active.fetchAdd(1, .acq_rel) + 1;
            defer _ = self.active.fetchSub(1, .acq_rel);
            var prev = self.peak_active.load(.acquire);
            while (cur > prev) {
                if (self.peak_active.cmpxchgWeak(prev, cur, .acq_rel, .acquire)) |now| {
                    prev = now;
                } else break;
            }
            const prompt = switch (req.messages[0]) {
                .user => |u| u.text,
                else => "",
            };
            if (std.mem.startsWith(u8, prompt, "par:")) {
                if (cur >= 2) self.barrier.set(self.io);
                self.barrier.waitTimeout(self.io, .{
                    .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake },
                }) catch {}; // ziglint-ignore: Z026
            }
            const reply_text = a.print("echo:{s}:{s}", .{ req.model, prompt }) catch return .oom;
            return .{ .ok = .{
                .text = reply_text,
                .thinking = "",
                .finish = .stop,
                .model = a.dupe(u8, req.model) catch return .oom,
                .usage = .{ .input = 5, .output = 3 },
            } };
        }

        fn transcribe(
            ctx: *anyopaque,
            a: Allocator,
            req: provider.TranscribeRequest,
        ) provider.TranscribeOutcome {
            const self: *Self = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .acq_rel);
            const reply_text = a.print(
                "stt:{s}:{d}:{d}",
                .{ req.media_type, req.data.len, req.terms.len },
            ) catch return .oom;
            return .{ .ok = .{
                .text = reply_text,
                .model = a.dupe(u8, req.model orelse "fake/stt") catch return .oom,
            } };
        }

        fn list(_: *anyopaque, a: Allocator) Allocator.Error![]const models.Info {
            var lvls: std.EnumArray(protocol.Level, bool) = .initFill(false);
            lvls.set(.off, true);
            lvls.set(.high, true);
            const items = try a.alloc(models.Info, 2);
            items[0] = .{
                .name = "fast",
                .provider = "fake",
                .full_name = "fake/fast",
                .kind = .chat,
                .context_window = 128_000,
                .max_output = 8_192,
                .images = true,
                .levels = lvls,
                .cost = .{ .input = 1.0, .output = 2.0 },
            };
            items[1] = .{
                .name = "stt",
                .provider = "fake",
                .full_name = "fake/stt",
                .kind = .transcription,
                .context_window = 0,
                .max_output = 0,
                .images = false,
                .levels = .initFill(false),
                .cost = null,
                .default = true,
            };
            return items;
        }
    };

    var fake: FakeModels = .{ .io = testing.io };
    var ctx = dir.context();
    ctx.env.gpa = testing.allocator;
    ctx.env.lua.model_calls = 4;
    ctx.env.lua.calls = 0;
    ctx.runtime = .{
        .ptr = &fake,
        .vtable = &.{
            .model_text = FakeModels.text,
            .model_transcribe = FakeModels.transcribe,
            .model_list = FakeModels.list,
        },
    };

    const out = try execute(ctx, arena, .{
        .script = .{ .value =
        \\local ms = jig.models.list()
        \\assert(#ms == 2 and ms[1].full_name == "fake/fast" and ms[1].kind == "chat")
        \\assert(ms[1].images == true and ms[1].default == false)
        \\assert(ms[2].full_name == "fake/stt" and ms[2].kind == "transcription" and ms[2].default == true)
        \\assert(ms[1].context_window == 128000 and ms[1].cost.output == 2.0)
        \\assert(#ms[1].thinking == 2)
        \\assert(not pcall(jig.models.text, {}))
        \\assert(not pcall(jig.models.text, { prompt = "missing model" }))
        \\assert(not pcall(jig.models.transcribe, {}))
        \\assert(not pcall(jig.models.transcribe, { data = "RIFF", media_type = "audio/wav" }))
        \\local r1, e1 = jig.models.text({ model = "fake/fast", prompt = "one" })
        \\assert(e1 == nil and r1.text == "echo:fake/fast:one" and r1.usage.output == 3)
        \\local stt, serr = jig.models.transcribe({
        \\  model = "fake/stt", data = "RIFF", media_type = "audio/wav", terms = { "Jig", "libvaxis" },
        \\})
        \\assert(serr == nil and stt.text == "stt:audio/wav:4:2" and stt.model == "fake/stt")
        \\local res, errs = jig.async.all(
        \\  function()
        \\    local r, e = jig.models.text({ model = "fake/fast", prompt = "par:a" })
        \\    assert(e == nil, tostring(e))
        \\    return r.text
        \\  end,
        \\  function()
        \\    local r, e = jig.models.text({ model = "fake/fast", prompt = "par:b" })
        \\    assert(e == nil, tostring(e))
        \\    return r.text
        \\  end
        \\)
        \\assert(errs[1] == nil and errs[2] == nil)
        \\local r5, e5 = jig.models.transcribe({ model = "fake/stt", data = "x", media_type = "audio/wav" })
        \\assert(r5 == nil and e5:find("model call limit reached", 1, true), tostring(e5))
        \\return res[1] .. "|" .. res[2]
        },
    });
    try testing.expect(!out.is_error);
    try testing.expectEqualStrings("echo:fake/fast:par:a|echo:fake/fast:par:b", out.text);
    try testing.expectEqual(@as(u32, 4), fake.calls.load(.acquire));
    try testing.expect(fake.peak_active.load(.acquire) >= 2);
}

test "lua tool sends a schema with jig.models.text and returns the reply's data" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    const FakeModel = struct {
        fn text(_: *anyopaque, a: Allocator, req: provider.ChatRequest) provider.ChatOutcome {
            const sent = req.schema orelse return .{ .err = "no schema" };
            if (!std.mem.eql(u8, sent, "{\"type\":\"object\"}")) return .{ .err = "wrong schema" };
            const reply = a.dupe(u8, "{\"route\":\"wake\",\"ids\":[4,5]}") catch return .oom;
            return .{ .ok = .{
                .text = reply,
                .data = std.json.parseFromSliceLeaky(std.json.Value, a, reply, .{}) catch return .oom,
                .thinking = "",
                .finish = .stop,
                .model = "fake/default",
                .usage = .{},
            } };
        }
    };
    var fake: FakeModel = .{};
    var ctx = dir.context();
    ctx.env.gpa = testing.allocator;
    ctx.runtime = .{ .ptr = &fake, .vtable = &.{ .model_text = FakeModel.text } };
    const out = try execute(ctx, arena, .{ .script = .{ .value =
        \\local function ask()
        \\  local reply, err = jig.models.text({ model = "fake/default", prompt = "hi", schema = { type = "object" } })
        \\  assert(reply, err)
        \\  return reply.data.route .. reply.data.ids[2]
        \\end
        \\local results = jig.async.all(ask, ask)
        \\return ask() .. results[1] .. results[2]
    } });
    try testing.expectEqualStrings("wake5wake5wake5", out.text);
    try testing.expect(!out.is_error);
}

test "lua tool answers jig.models.classify in parallel within the model call limit" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    const FakeModel = struct {
        fn classify(_: *anyopaque, a: Allocator, req: provider.ClassifyRequest) provider.ClassifyOutcome {
            const options = req.query.questions[0].kind.choice;
            const name = a.dupe(u8, options[1].name) catch return .oom;
            return .{ .ok = .{ .model = "fake/clef", .usage = .{}, .answers = a.dupe(provider.Answer, &.{
                .{ .name = "route", .value = .{ .choice = .{
                    .name = name,
                    .probabilities = &.{.{ .name = "wake", .value = 0.75 }},
                    .confidence = 0.5,
                } } },
            }) catch return .oom } };
        }
    };
    var fake: FakeModel = .{};
    var ctx = dir.context();
    ctx.env.gpa = testing.allocator;
    ctx.env.lua.model_calls = 3;
    ctx.runtime = .{ .ptr = &fake, .vtable = &.{ .model_classify = FakeModel.classify } };
    const out = try execute(ctx, arena, .{ .script = .{ .value =
        \\local function ask()
        \\  local reply = assert(jig.models.classify({
        \\    model = "fake/clef",
        \\    input = "x",
        \\    questions = { route = { prompt = "?", options = { "drop", "wake" } } },
        \\  }))
        \\  return reply.answers.route.choice .. reply.answers.route.probabilities.wake
        \\end
        \\local results = jig.async.all(ask, ask)
        \\local first = ask()
        \\local ok, err = pcall(ask)
        \\assert(not ok and err:find("model call limit reached", 1, true), err)
        \\return first .. results[1] .. results[2]
    } });
    try testing.expectEqualStrings("wake0.75wake0.75wake0.75", out.text);
    try testing.expect(!out.is_error);
}

test "lua tool exposes read-only introspection and withholds host capabilities" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    const FakeRuntime = struct {
        fn agentsList(_: *anyopaque, a: Allocator) Allocator.Error![]const AgentSummary {
            const list = try a.alloc(AgentSummary, 2);
            list[0] = .{
                .id = "sess-1",
                .name = "default",
                .title = "Main",
                .state = "running",
                .model = "fake/m",
                .thinking = "medium",
                .cwd = "/repo",
                .running_jobs = 1,
            };
            list[1] = .{
                .id = "sess-1/1",
                .parent = "sess-1",
                .name = "reviewer",
                .title = "Review",
                .state = "quiescent",
                .cwd = "/repo",
            };
            return list;
        }

        fn agentsDefs(_: *anyopaque, _: []const u8, a: Allocator) Allocator.Error![]const AgentDefInfo {
            const tools_slice = try a.alloc([]const u8, 2);
            tools_slice[0] = "read";
            tools_slice[1] = "lua";
            const defs = try a.alloc(AgentDefInfo, 1);
            defs[0] = .{
                .name = "reviewer",
                .description = "Reviews diffs.",
                .model = "fake/m",
                .thinking = "high",
                .tools = tools_slice,
            };
            return defs;
        }

        fn readHistory(
            _: *anyopaque,
            target_agent: ?[]const u8,
            a: Allocator,
            query: Journal.HistoryQuery,
        ) HistoryError!?Journal.HistoryPage {
            if (target_agent) |target| if (target.len == 0 or std.mem.eql(u8, target, "missing")) return null;
            if (query.name) |name| if (std.mem.eql(u8, name, "ci.done")) {
                const entries = try a.alloc(Journal.Snapshot, 1);
                entries[0] = .{
                    .id = 1,
                    .agent = "sess-1/2",
                    .time = 1000,
                    .body = .{ .user = .{ .text = try a.dupe(u8, name) } },
                };
                return .{ .entries = entries, .total = 1 };
            };
            const entries = try a.alloc(Journal.Snapshot, 6);
            entries[0] = .{ .id = 1, .agent = "sess-1/2", .time = 1000, .body = .{ .user = .{ .text = "hello" } } };
            entries[1] = .{
                .id = 2,
                .agent = "sess-1/2",
                .time = 2000,
                .body = .{ .assistant = .{ .text = "hi there", .thinking = "", .calls = &.{} } },
            };
            entries[2] = .{
                .id = 3,
                .agent = "sess-1/2",
                .time = 2100,
                .body = .{ .tool_call = .{
                    .call_id = "n1",
                    .parent_call_id = "p1",
                    .name = "docs__list",
                    .args_json = "{\"dir\":\"src\"}",
                } },
            };
            entries[3] = .{
                .id = 4,
                .agent = "sess-1/2",
                .time = 2200,
                .body = .{ .tool_result = .{
                    .call_id = "n1",
                    .parent_call_id = "p1",
                    .is_error = true,
                    .text = "nested out",
                    .details = "{\"code\":3}",
                    .images = &.{},
                } },
            };
            entries[4] = .{
                .id = 5,
                .agent = "sess-1/2",
                .time = 2300,
                .body = .{ .post = .{
                    .name = "secret.user",
                    .text = "user only",
                    .visibility = .user,
                } },
            };
            entries[5] = .{
                .id = 6,
                .agent = "sess-1/2",
                .time = 2400,
                .body = .{ .post = .{
                    .name = "ci.status",
                    .text = "passed",
                    .data = "{\"token\":\"supersecret\"}",
                } },
            };
            return try Journal.filterAndSliceSnapshots(a, entries, query);
        }

        fn readSubtreeHistory(
            _: *anyopaque,
            target_agent: ?[]const u8,
            a: Allocator,
            query: Journal.HistoryQuery,
            _: ?*const Latch,
        ) HistoryError!?Journal.HistoryPage {
            if (target_agent) |target| if (target.len == 0 or std.mem.eql(u8, target, "missing")) return null;
            if (query.limit != 100 and query.limit != null) return error.ReadFailed;
            const entries = try a.alloc(Journal.Snapshot, 1);
            entries[0] = .{
                .id = 1,
                .agent = "sess-1/3",
                .time = 3000,
                .body = .{ .post = .{
                    .name = "ci.note",
                    .text = "sub",
                    .data = "{\"secret\":\"hidden\"}",
                } },
            };
            return try Journal.filterAndSliceSnapshots(a, entries, query);
        }

        fn fillUsage(
            _: *anyopaque,
            _: []const u8,
            target_agent: ?[]const u8,
            _: Allocator,
            status: *ui_status.Status,
            agent_only: bool,
        ) Allocator.Error!bool {
            if (target_agent) |id| {
                if (std.mem.eql(u8, id, "missing") or id.len == 0) return false;
            }
            status.usage = if (agent_only)
                .{ .input = 40, .output = 10, .cache_read = 5 }
            else
                .{ .input = 100, .output = 40, .cache_read = 20 };
            status.cost = .{ .usd = 0.05 };
            status.context = .{ .tokens = 120, .window = 100_000 };
            return true;
        }
    };

    var jobs: tools.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();

    const def: agents.Definition = .{ .name = "reviewer", .description = "Reviews diffs." };
    var sentinel: u8 = 0;
    var ctx = dir.context();
    ctx.env.gpa = testing.allocator;
    ctx.env.metadata = .{
        .session = "sess-1",
        .agent_id = "sess-1/2",
        .parent = "sess-1",
        .agent = &def,
        .model = "fake/m",
        .thinking = "high",
        .cwd = "/repo",
    };
    ctx.env.lua = .{
        .memory = 16 * 1024 * 1024,
        .output_bytes = 32 * 1024,
        .output_lines = 500,
        .calls = 50,
        .model_calls = 12,
        .store_bytes = 1024 * 1024,
    };
    ctx.runtime = .{
        .ptr = &sentinel,
        .agent_id = "sess-1/2",
        .vtable = &.{
            .agents_list = FakeRuntime.agentsList,
            .agents_defs = FakeRuntime.agentsDefs,
            .read_history = FakeRuntime.readHistory,
            .read_subtree_history = FakeRuntime.readSubtreeHistory,
            .fill_usage = FakeRuntime.fillUsage,
        },
        .direct_jobs = &jobs,
    };

    const out = try execute(ctx, arena, .{
        .script = .{ .value =
        \\-- Security invariants: host globals and extension APIs are absent.
        \\assert(io == nil and os == nil and debug == nil)
        \\assert(require == nil and dofile == nil and loadfile == nil)
        \\assert(jig.fs == nil and jig.exec == nil and jig.auth == nil and jig.vars == nil)
        \\assert(jig.on == nil and jig.tool == nil and jig.model == nil)
        \\assert(jig.ui.action == nil and jig.ui.list == nil)
        \\-- jig.agent
        \\assert(jig.agent.id == "sess-1/2" and jig.agent.session == "sess-1")
        \\assert(jig.agent.number == nil and jig.agent.parent == "sess-1")
        \\assert(jig.agent.name == "reviewer" and jig.agent.model == "fake/m")
        \\assert(jig.agent.thinking == "high" and jig.agent.cwd == "/repo")
        \\-- jig.agents
        \\local list = jig.agents.list()
        \\assert(#list == 2 and list[1].id == "sess-1" and list[1].number == nil and list[1].parent == nil)
        \\assert(list[1].state == "running" and list[1].running_jobs == 1)
        \\assert(list[2].id == "sess-1/1" and list[2].number == nil and list[2].parent == "sess-1")
        \\assert(list[2].state == "quiescent")
        \\local defs = jig.agents.definitions()
        \\assert(#defs == 1 and defs[1].name == "reviewer" and #defs[1].tools == 2)
        \\-- jig.jobs & empty-array JSON encoding
        \\assert(#jig.jobs.list() == 0 and jig.json.encode(jig.jobs.list()) == "[]")
        \\assert(jig.jobs.get(99) == nil)
        \\assert(jig.json.encode(jig.models.list()) == "[]")
        \\-- jig.history (script visibility strips user-only posts and post.data)
        \\local entries, total = jig.history({ kind = "user" })
        \\assert(total == 1 and #entries == 1 and entries[1].text == "hello" and entries[1].time == 1.0)
        \\local empty_hist = jig.history({ tool = "no_such_tool" })
        \\assert(jig.json.encode(empty_hist) == "[]")
        \\assert(jig.history({ name = "ci.done" })[1].text == "ci.done")
        \\local all_entries, all_total = jig.history()
        \\assert(all_total == 5 and all_entries[2].text == "hi there" and all_entries[2].agent == "sess-1/2")
        \\assert(jig.json.encode(all_entries[2].calls) == "[]")
        \\assert(all_entries[3].kind == "tool_call" and all_entries[3].name == "docs.list")
        \\assert(all_entries[3].parent_call_id == "p1" and all_entries[3].args.dir == "src")
        \\assert(all_entries[4].kind == "tool_result" and all_entries[4].is_error == true)
        \\assert(all_entries[4].parent_call_id == "p1" and all_entries[4].details.code == 3)
        \\assert(all_entries[5].kind == "post" and all_entries[5].text == "passed" and all_entries[5].data == nil)
        \\assert(#jig.history({ text = "supersecret" }) == 0)
        \\assert(#jig.history({ name = "secret.user" }) == 0)
        \\local mh, mherr = jig.history({ agent = "missing" })
        \\assert(mh == nil and mherr == "unknown agent missing")
        \\local eh, eherr = jig.history({ agent = "" })
        \\assert(eh == nil and eherr == "unknown agent")
        \\local sub, sub_total = jig.history({ include_children = true })
        \\assert(sub_total == 1 and sub[1].agent == "sess-1/3" and sub[1].data == nil)
        \\local sub_all, sub_all_n = jig.history({ include_children = true, limit = false })
        \\assert(sub_all_n == 1 and #sub_all == 1)
        \\-- jig.usage
        \\local u = jig.usage()
        \\assert(u.input == 100 and u.output == 40 and u.context.window == 100000)
        \\local self_u = jig.usage({ include_children = false })
        \\assert(self_u.input == 40 and self_u.output == 10)
        \\local mu, merr = jig.usage({ agent = "missing" })
        \\assert(mu == nil and merr == "unknown agent missing")
        \\local eu, eerr = jig.usage({ agent = "" })
        \\assert(eu == nil and eerr == "unknown agent")
        \\assert(not pcall(jig.usage, "agent"))
        \\assert(not pcall(jig.usage, { include_children = "no" }))
        \\assert(not pcall(jig.usage, { bogus = true }))
        \\-- jig.limits
        \\assert(jig.limits.calls == 50 and jig.limits.model_calls == 12)
        \\assert(jig.limits.store_bytes == 1024 * 1024 and jig.limits.output_lines == 500)
        \\return "ok"
        },
    });
    try testing.expect(!out.is_error);
    try testing.expectEqualStrings("ok", out.text);
}

test "lua script manages surfaces via jig.ui.surfaces and opens dialogs via jig.ui.dialog" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const FakeUi = struct {
        const Self = @This();
        gpa: Allocator,
        list: std.ArrayList(protocol.Surface) = .empty,
        persisted: std.ArrayList(bool) = .empty,
        open_hints: std.ArrayList(bool) = .empty,
        opened: u32 = 0,
        closed: u32 = 0,
        last_activity: []const u8 = "",

        fn deinit(self: *Self) void {
            for (self.list.items) |surf| surf.deinit(self.gpa);
            self.list.deinit(self.gpa);
            self.persisted.deinit(self.gpa);
            self.open_hints.deinit(self.gpa);
            if (self.last_activity.len > 0) self.gpa.free(self.last_activity);
            self.* = undefined;
        }

        fn setSurface(
            ptr: *anyopaque,
            agent_id: []const u8,
            id: []const u8,
            spec: ?tools.Runtime.SurfaceSpec,
        ) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            for (self.list.items, 0..) |*existing, idx| {
                if (!std.mem.eql(u8, existing.id, id)) continue;
                if (spec) |s| {
                    const next_ver = existing.version + 1;
                    const copy = try (protocol.Surface{
                        .id = id,
                        .agent = agent_id,
                        .title = s.title,
                        .parts = s.parts,
                        .data = .{ .text = s.data },
                        .actions = s.actions,
                        .version = next_ver,
                        .updated_ms = 1000,
                    }).dupe(self.gpa);
                    existing.deinit(self.gpa);
                    existing.* = copy;
                    self.persisted.items[idx] = s.persist;
                    self.open_hints.items[idx] = s.open;
                } else {
                    existing.deinit(self.gpa);
                    _ = self.list.orderedRemove(idx);
                    _ = self.persisted.orderedRemove(idx);
                    _ = self.open_hints.orderedRemove(idx);
                }
                return;
            }
            const s = spec orelse return;
            const copy = try (protocol.Surface{
                .id = id,
                .agent = agent_id,
                .title = s.title,
                .parts = s.parts,
                .data = .{ .text = s.data },
                .actions = s.actions,
                .version = 1,
                .updated_ms = 1000,
            }).dupe(self.gpa);
            try self.list.append(self.gpa, copy);
            try self.persisted.append(self.gpa, s.persist);
            try self.open_hints.append(self.gpa, s.open);
        }

        fn getSurface(ptr: *anyopaque, alloc: Allocator, id: []const u8) Allocator.Error!?tools.Runtime.Surface {
            const self: *Self = @ptrCast(@alignCast(ptr));
            for (self.list.items) |surf| {
                if (std.mem.eql(u8, surf.id, id)) return .{ .surface = try surf.dupe(alloc) };
            }
            return null;
        }

        fn listSurfaces(ptr: *anyopaque, alloc: Allocator) Allocator.Error![]const tools.Runtime.Surface {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const out = try alloc.alloc(tools.Runtime.Surface, self.list.items.len);
            for (self.list.items, 0..) |surf, i| out[i] = .{ .surface = try surf.dupe(alloc) };
            return out;
        }

        fn openDialog(ptr: *anyopaque, _: []const u8, dialog: dialogs.Dialog) Allocator.Error!u32 {
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.opened += 1;
            if (dialog.activity.len > 0) {
                if (self.last_activity.len > 0) self.gpa.free(self.last_activity);
                self.last_activity = try self.gpa.dupe(u8, dialog.activity);
            }
            return self.opened;
        }

        fn waitDialog(
            _: *anyopaque,
            alloc: Allocator,
            id: u32,
            _: *const Latch,
            _: ?std.Io.Timestamp,
            _: ?*tools.Context.RestartPoint,
        ) Allocator.Error!dialogs.Answer {
            if (id == 1) {
                const picks = try alloc.alloc([]const dialogs.Choice, 2);
                picks[0] = try alloc.dupe(dialogs.Choice, &.{.{ .index = 1 }});
                picks[1] = try alloc.dupe(dialogs.Choice, &.{.{ .index = 0, .text = try alloc.dupe(u8, "custom") }});
                return .{ .chosen = picks };
            }
            return .cancel;
        }

        fn closeDialog(ptr: *anyopaque, _: u32) void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.closed += 1;
        }
    };

    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var fake: FakeUi = .{ .gpa = testing.allocator };
    defer fake.deinit();

    var ctx = dir.context();
    ctx.env.gpa = testing.allocator;
    ctx.runtime = .{
        .ptr = &fake,
        .agent_id = "sess/2",
        .vtable = &.{
            .surfaces_set = FakeUi.setSurface,
            .surfaces_get = FakeUi.getSurface,
            .surfaces_list = FakeUi.listSurfaces,
            .dialog_open = FakeUi.openDialog,
            .dialog_wait = FakeUi.waitDialog,
            .dialog_close = FakeUi.closeDialog,
        },
    };

    const out = try execute(ctx, arena, .{
        .script = .{ .value =
        \\assert(jig.ui.surfaces.get("dash") == nil)
        \\assert(#jig.ui.surfaces.list() == 0)
        \\jig.ui.surfaces.set("dash", {
        \\  title = "Dashboard",
        \\  body = { { bundle = { ["text/html"] = "<div/>", ["text/plain"] = "dash" } } },
        \\  data = { count = 1 },
        \\  actions = { "dash.refresh" },
        \\}, { persist = true, open = true })
        \\jig.ui.surfaces.set("rows", {
        \\  body = { "ok ", { "now", { role = "accent", bold = true } } },
        \\})
        \\local s = jig.ui.surfaces.get("dash")
        \\assert(s.id == "dash" and s.agent == "sess/2" and s.version == 1)
        \\assert(s.title == "Dashboard" and s.data.count == 1 and s.actions[1] == "dash.refresh")
        \\assert(s.body[1].bundle["text/html"] == "<div/>")
        \\local list = jig.ui.surfaces.list()
        \\assert(#list == 2 and list[1].id == "dash" and list[2].id == "rows")
        \\jig.ui.surfaces.set("rows", nil)
        \\assert(jig.ui.surfaces.get("rows") == nil)
        \\local ran = nil
        \\local d = jig.ui.dialog({
        \\  activity = "Approve deploy",
        \\  items = {
        \\    { text = "Target?", options = {
        \\      { label = "Staging", value = "stg" },
        \\      { label = "Prod", value = "prd" },
        \\    } },
        \\    { text = "Reason?", options = { { label = "Note", input = true } } },
        \\  },
        \\  execute = function(_, ans) ran = ans[1] end,
        \\})
        \\local ans = d:wait()
        \\assert(ans[1] == "prd" and ans[2] == "custom" and ran == "prd")
        \\local leaked = jig.ui.dialog({ items = { { options = { "Ok" } } } })
        \\assert(leaked.id == 2)
        \\return "ok"
        },
    });
    try testing.expect(!out.is_error);
    try testing.expectEqualStrings("ok", out.text);
    try testing.expectEqual(@as(usize, 1), fake.list.items.len);
    try testing.expect(fake.persisted.items[0]);
    try testing.expect(fake.open_hints.items[0]);
    try testing.expectEqualStrings("Approve deploy", fake.last_activity);
    try testing.expectEqual(@as(u32, 1), fake.closed);
}

test "lua tool describe includes full jig.ui.surfaces and jig.ui.dialog API docs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const desc = try describe(arena, .{}, .{});
    try testing.expect(std.mem.find(u8, desc, "function jig.ui.surfaces.set(id, surface, opts) end") != null);
    try testing.expect(std.mem.find(u8, desc, "function jig.ui.surfaces.get(id) end") != null);
    try testing.expect(std.mem.find(u8, desc, "function jig.ui.surfaces.list() end") != null);
    try testing.expect(std.mem.find(u8, desc, "@alias jig.Option string|{ label: string, description?:") != null);
    try testing.expect(std.mem.find(u8, desc, "function jig.ui.dialog(spec) end") != null);
    try testing.expect(std.mem.find(u8, desc, "@alias jig.SurfaceSpec") != null);
    try testing.expect(std.mem.find(u8, desc, "@alias jig.Dialog") != null);
    const expected_roles = "'normal'|'muted'|'accent'|'added'|'removed'|'warning'|'error'|'hint'";
    const expected_file = "file?: { path: string, start?: integer, highlights?: table[] }";
    try testing.expect(std.mem.find(u8, desc, expected_roles) != null);
    try testing.expect(std.mem.find(u8, desc, expected_file) != null);
}

test "lua dialog wait rejects forged, negative, float, and unowned dialog IDs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Tracker = struct {
        const Self = @This();
        io: std.Io,
        waited: std.atomic.Value(u32) = .init(0),
        aborted: std.atomic.Value(bool) = .init(false),
        opened: u32 = 0,
        closed: u32 = 0,

        fn open(ptr: *anyopaque, _: []const u8, _: dialogs.Dialog) Allocator.Error!u32 {
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.opened += 1;
            return self.opened;
        }
        fn wait(
            ptr: *anyopaque,
            _: Allocator,
            _: u32,
            abort: *const Latch,
            _: ?std.Io.Timestamp,
            _: ?*tools.Context.RestartPoint,
        ) Allocator.Error!dialogs.Answer {
            const self: *Self = @ptrCast(@alignCast(ptr));
            _ = self.waited.fetchAdd(1, .acq_rel);
            var wake: std.Io.Event = .unset;
            var listener: Latch.Listener = .{ .event = &wake };
            abort.listen(self.io, &listener);
            defer abort.unlisten(self.io, &listener);
            const limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
            wake.waitTimeout(self.io, limit) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
            if (abort.isSet()) self.aborted.store(true, .release);
            return .cancel;
        }
        fn close(ptr: *anyopaque, _: u32) void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.closed += 1;
        }
    };

    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var tracker: Tracker = .{ .io = testing.io };
    var ctx = dir.context();
    ctx.env.gpa = testing.allocator;
    ctx.runtime = .{
        .ptr = &tracker,
        .vtable = &.{
            .dialog_open = Tracker.open,
            .dialog_wait = Tracker.wait,
            .dialog_close = Tracker.close,
        },
    };

    const forged = try execute(ctx, arena, .{ .script = .{ .value =
        \\local d = jig.ui.dialog({ items = { { options = { "Ok" } } } })
        \\local co = coroutine.create(function() return d:wait() end)
        \\local ok, err = coroutine.resume(co)
        \\assert(not ok and tostring(err):find("cannot wait here", 1, true), tostring(err))
        \\coroutine.yield("forged", -1)
    } });
    try testing.expect(forged.is_error);
    try testing.expectStringStartsWith(forged.text, "cannot yield from top-level script");
    try testing.expectEqual(@as(u32, 0), tracker.waited.load(.acquire));
    try testing.expectEqual(@as(u32, 1), tracker.closed);

    const timed = try execute(ctx, arena, .{ .script = .{ .value =
        \\local d = jig.ui.dialog({ items = { { options = { "Ok" } } } })
        \\local ok, err = jig.async.timeout(0.02, function()
        \\  return d:wait()
        \\end)
        \\assert(ok == false and err == "timeout", tostring(err))
        \\d:close()
        \\return "timed_out"
    } });
    try testing.expect(!timed.is_error);
    try testing.expectEqualStrings("timed_out", timed.text);
    try testing.expectEqual(@as(u32, 1), tracker.waited.load(.acquire));
    try testing.expect(tracker.aborted.load(.acquire));
    try testing.expectEqual(@as(u32, 2), tracker.closed);

    const same_turn_close = try execute(ctx, arena, .{ .script = .{ .value =
        \\local d = jig.ui.dialog({ items = { { options = { "Ok" } } } })
        \\local t = jig.async.start(function() return d:wait() end)
        \\d:close()
        \\local ok, ans = t:wait()
        \\assert(ok == true and ans == nil, tostring(ok) .. ":" .. tostring(ans))
        \\return "closed_clean"
    } });
    try testing.expectEqualStrings("closed_clean", same_turn_close.text);
    try testing.expect(!same_turn_close.is_error);
    try testing.expectEqual(@as(u32, 1), tracker.waited.load(.acquire));
    try testing.expectEqual(@as(u32, 3), tracker.closed);
}

const Counting = struct {
    started: std.atomic.Value(u32) = .init(0),
    ended: std.atomic.Value(u32) = .init(0),
    stopped: std.atomic.Value(u32) = .init(0),

    fn tool(self: *Counting) tools.Tool {
        return .{
            .name = "count",
            .description = "Passes 1, 2, and so on up to `last`.",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"last\":{\"type\":\"integer\"}}}",
            .callback = true,
            .execute = count,
            .ctx = self,
        };
    }

    fn count(tool_self: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
        const self: *Counting = @ptrCast(@alignCast(tool_self.ctx orelse unreachable));
        _ = self.started.fetchAdd(1, .monotonic);
        defer _ = self.ended.fetchAdd(1, .monotonic);
        const args = std.json.parseFromSliceLeaky(struct { last: u32 = 1000 }, arena, args_json, .{}) catch
            return tools.fail(arena, "bad arguments", .{});
        const callback = ctx.call.callback orelse return tools.plainResult(arena, "no callback", false);
        for (1..args.last + 1) |number| {
            const text = arena.print("{{\"n\":{d}}}", .{number}) catch return tools.fail(arena, "out of memory", .{});
            switch (callback.call(callback.ctx, text)) {
                .more => {},
                .done => |json| {
                    var result = tools.plainResult(arena, json, false);
                    result.details_json = json;
                    return result;
                },
                .aborted => {
                    _ = self.stopped.fetchAdd(1, .monotonic);
                    return tools.plainResult(arena, "aborted", true);
                },
            }
        }
        return tools.plainResult(arena, "counted", false);
    }
};

test "lua tool passes each value of a call to its callback until the callback returns a value" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    var counting: Counting = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(counting.tool());
    try builder.register(.{
        .name = "echo",
        .description = "Echoes.",
        .parameters_json = "{}",
        .execute = struct {
            fn run(_: *const tools.Tool, _: tools.Context, a: Allocator, json: []const u8) tools.Result {
                return tools.plainResult(a, json, false);
            }
        }.run,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const cases = [_]struct { script: []const u8, text: []const u8, stopped: u32 = 0, is_error: bool = false }{
        .{ .script =
        \\local seen = {}
        \\local value, err = jig.tools.count({}, function(item)
        \\  seen[#seen + 1] = item.n
        \\  if item.n == 3 then return { total = #seen } end
        \\end)
        \\return value.total, err
        , .text = "3" },
        .{ .script = "return jig.tools.count({ last = 2 }, function() end)", .text = "counted" },
        .{ .script = "return (jig.tools.count({}, function() return false end))", .text = "false" },
        .{ .script = "return (jig.tools.count({ last = 1 }, nil))", .text = "no callback" },
        .{ .script =
        \\return (jig.tools.count({}, function(item) return (jig.tools.echo({ n = item.n })) end))
        , .text = "{\"n\":1}" },
        .{ .script =
        \\local ok, err = pcall(jig.tools.count, {}, function() error("broken") end)
        \\return ok, err
        , .text = "false\nscript:1: broken", .stopped = 1 },
        .{ .script =
        \\local ok = pcall(jig.tools.count, {}, function() return print end)
        \\return ok
        , .text = "false", .stopped = 1 },
        .{ .script =
        \\local ok, err = pcall(jig.tools.count, {}, 7)
        \\return err
        , .text = "the callback must be a function" },
        .{ .script =
        \\local out
        \\jig.tools.echo({}, function(value) out = value end)
        \\return out
        , .text = "{}" },
        .{ .script =
        \\local _, err = jig.tools.count({ background = true }, print)
        \\return err
        , .text = "count: a call with a callback cannot run in the background" },
        .{ .script =
        \\local function watch(last)
        \\  return function()
        \\    return (jig.tools.count({}, function(item)
        \\      jig.tools.echo({})
        \\      if item.n == last then return item.n end
        \\    end))
        \\  end
        \\end
        \\local results, errors = jig.async.all(watch(4), watch(2), function() error("other", 0) end)
        \\return results[1], results[2], errors[3]
        , .text = "4\n2\nother" },
    };
    for (cases) |case| {
        counting = .{};
        const out = try execute(ctx, arena, .{ .script = .{ .value = case.script } });
        try testing.expectEqualStrings(case.text, out.text);
        try testing.expect(!out.is_error);
        try testing.expectEqual(case.stopped, counting.stopped.load(.monotonic));
    }
}

test "calls in jig.async do not pass their output to the script's caller" {
    const Passed = struct {
        fn pass(ctx: *anyopaque, _: []const u8) tools.Callback.Answer {
            const count: *std.atomic.Value(u32) = @ptrCast(@alignCast(ctx));
            _ = count.fetchAdd(1, .monotonic);
            return .more;
        }
    };
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    var counting: Counting = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(counting.tool());
    const registry = builder.registry();
    var passed: std.atomic.Value(u32) = .init(0);
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };
    ctx.call.callback = .{ .ctx = &passed, .call = Passed.pass };
    const out = try execute(ctx, arena, .{ .script = .{
        .value = "jig.async.all(function() jig.tools.count({ last = 2 }) end)",
    } });
    try testing.expect(!out.is_error);
    try testing.expectEqual(0, passed.load(.monotonic));
}

test "lua tool frees the calls with callbacks that a script made" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    var counting: Counting = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(counting.tool());
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };
    const out = try execute(ctx, arena, .{ .script = .{ .value =
        \\for i = 1, 20 do jig.tools.count({}, function() return i end) end
        \\coroutine.wrap(function() pcall(jig.tools.count, {}, coroutine.yield) end)()
        \\error("stop", 0)
    } });
    try testing.expect(out.is_error);
    const started = counting.started.load(.monotonic);
    try testing.expect(started >= 20);
    try testing.expectEqual(started, counting.ended.load(.monotonic));
}

test "a pending restart ends a script that waits for the next value of a call" {
    const Quiet = struct {
        fn wait(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            var wake: std.Io.Event = .unset;
            var listener: Latch.Listener = .{ .event = &wake };
            ctx.call.abort.listen(ctx.env.io, &listener);
            defer ctx.call.abort.unlisten(ctx.env.io, &listener);
            wake.waitUncancelable(ctx.env.io);
            return tools.plainResult(arena, "aborted", true);
        }
    };
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "quiet",
        .description = "Waits.",
        .parameters_json = "{}",
        .callback = true,
        .execute = Quiet.wait,
    });
    const registry = builder.registry();
    const Setter = struct {
        fn run(io: std.Io, latch: *Latch) void {
            io.sleep(.fromMilliseconds(20), .awake) catch return;
            latch.set(io);
        }
    };
    for ([_][]const u8{
        "print('before'); jig.tools.quiet({}, print); print('after')",
        "print('before'); jig.async.all(function() jig.tools.quiet({}, print) end); print('after')",
    }) |script| {
        var pending: Latch = .{};
        var point: tools.Call.RestartPoint = .{ .pending = &pending };
        var ctx = dir.context();
        ctx.runtime = .{ .tools = .{ .registry = &registry } };
        ctx.call.restart = &point;
        var setter = try testing.io.concurrent(Setter.run, .{ testing.io, &pending });
        defer setter.cancel(testing.io);
        const out = try execute(ctx, arena, .{ .script = .{ .value = script } });
        try testing.expect(point.didYield());
        try testing.expect(!point.inSafeWait());
        try testing.expect(std.mem.find(u8, out.text, "before") != null);
        try testing.expect(std.mem.find(u8, out.text, "after") == null);
    }
}

test "async calls ended by their callback return their values and reap safely" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    var counting: Counting = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(counting.tool());
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };
    const out = try execute(ctx, arena, .{ .script = .{ .value =
        \\local res, errs = jig.async.all(
        \\  function()
        \\    local last
        \\    for i = 1, 8 do
        \\      local v, err = jig.tools.count({}, function(item) return item.n end)
        \\      assert(err == nil, err)
        \\      last = v
        \\    end
        \\    return last
        \\  end,
        \\  function()
        \\    local last
        \\    for i = 1, 8 do
        \\      local v, err = jig.tools.count({}, function(item) return item.n end)
        \\      assert(err == nil, err)
        \\      last = v
        \\    end
        \\    return last
        \\  end
        \\)
        \\assert(errs[1] == nil and errs[2] == nil)
        \\return res[1] .. "," .. res[2]
    } });
    try testing.expect(!out.is_error);
    try testing.expectEqualStrings("1,1", out.text);
    try testing.expectEqual(16, counting.ended.load(.monotonic));
}

test "lua tool jig.async structured concurrency primitives, cancellation, and implicit drain" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    const Blocker = struct {
        const Self = @This();
        started: std.atomic.Value(u32) = .init(0),
        aborted: std.atomic.Value(u32) = .init(0),
        ready: std.Io.Event = .unset,

        fn exec(tool: *const tools.Tool, ctx: tools.Context, call_arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            _ = self.started.fetchAdd(1, .acq_rel);
            self.ready.set(ctx.env.io);
            const limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
            if (ctx.call.abort.wait(ctx.env.io, limit)) {
                _ = self.aborted.fetchAdd(1, .acq_rel);
                return tools.plainResult(call_arena, "aborted", true);
            }
            return tools.plainResult(call_arena, "timed out", false);
        }

        fn waitReady(tool: *const tools.Tool, ctx: tools.Context, call_arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            self.ready.waitUncancelable(ctx.env.io);
            return tools.plainResult(call_arena, "ready", false);
        }
    };

    var blocker: Blocker = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "block",
        .description = "Blocks until canceled.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &blocker,
        .execute = Blocker.exec,
    });
    try builder.register(.{
        .name = "wait_block",
        .description = "Waits until block has started.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &blocker,
        .execute = Blocker.waitReady,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const core_out = try execute(ctx, arena, .{ .script = .{ .value =
        \\assert(jig.parallel == nil)
        \\local t = jig.async.start(function() return 1, nil, 3 end)
        \\assert(t:done() == true)
        \\local ok, a, b, c = t:wait()
        \\assert(ok == true and a == 1 and b == nil and c == 3)
        \\local ok2, a2, b2, c2 = t:wait()
        \\assert(ok2 == true and a2 == 1 and b2 == nil and c2 == 3)
        \\
        \\local fail = jig.async.start(function() error("child boom") end)
        \\local fok, ferr = fail:wait()
        \\assert(fok == false and ferr:find("child boom", 1, true))
        \\
        \\local order = {}
        \\local ok_unwind, uerr = pcall(function()
        \\  local outer <close> = setmetatable({}, {
        \\    __close = function() order[#order + 1] = "outer" end,
        \\  })
        \\  local child <close> = jig.async.start(function()
        \\    local inner <close> = setmetatable({}, {
        \\      __close = function() order[#order + 1] = "inner" end,
        \\    })
        \\    jig.time.sleep(10)
        \\  end)
        \\  error("unwind")
        \\end)
        \\assert(not ok_unwind and uerr:find("unwind", 1, true))
        \\assert(order[1] == "inner" and order[2] == "outer", table.concat(order, ","))
        \\
        \\local slow = jig.async.start(function() jig.time.sleep(10); return "slow" end)
        \\local fast = jig.async.start(function() return "fast" end)
        \\local first = jig.async.waitany(slow, fast)
        \\assert(first == fast)
        \\slow:cancel()
        \\local sok, serr = slow:wait()
        \\assert(sok == false and serr == "canceled")
        \\
        \\local winner, rok, r1, r2 = jig.async.race(
        \\  function() jig.tools.block{}; return "loser" end,
        \\  function() jig.tools.wait_block{}; return "win", nil, 7 end
        \\)
        \\assert(winner == 2 and rok == true and r1 == "win" and r2 == nil)
        \\
        \\local tok, tval = jig.async.timeout(0.02, function()
        \\  jig.tools.block{}
        \\  return "never"
        \\end)
        \\assert(tok == false and tval == "timeout")
        \\
        \\local tok2, tv1, tv2 = jig.async.timeout(1, function() return "fast", 9 end)
        \\assert(tok2 == true and tv1 == "fast" and tv2 == 9)
        \\
        \\local empty_r, empty_e = jig.async.all()
        \\assert(next(empty_r) == nil and next(empty_e) == nil)
        \\
        \\local bad_start, bad_start_err = pcall(jig.async.start, 123)
        \\assert(not bad_start and bad_start_err:find("jig.async.start expects a function", 1, true))
        \\local bad_wait, bad_wait_err = pcall(jig.async.waitany)
        \\assert(not bad_wait and bad_wait_err:find("jig.async.waitany expects at least one task", 1, true))
        \\local bad_race, bad_race_err = pcall(jig.async.race)
        \\assert(not bad_race and bad_race_err:find("jig.async.race expects at least one function", 1, true))
        \\local bad_to, bad_to_err = pcall(jig.async.timeout, -1, function() end)
        \\assert(not bad_to and bad_to_err:find("non-negative", 1, true))
        \\
        \\local gate = jig.async.start(function() jig.time.sleep(0.01) end)
        \\local self_task
        \\local self_err
        \\self_task = jig.async.start(function()
        \\  gate:wait()
        \\  local ok_s, e_s = pcall(function() self_task:wait() end)
        \\  assert(not ok_s)
        \\  self_err = e_s
        \\end)
        \\assert(self_task:wait() == true)
        \\assert(self_err:find("cannot wait on self", 1, true), tostring(self_err))
        \\return "ok"
    } });
    try testing.expectEqualStrings("ok", core_out.text);
    try testing.expect(!core_out.is_error);
    try testing.expectEqual(@as(u32, 2), blocker.started.load(.acquire));
    try testing.expectEqual(@as(u32, 2), blocker.aborted.load(.acquire));

    blocker.ready.reset();
    const drain_out = try execute(ctx, arena, .{ .script = .{ .value =
        \\local leaked = jig.async.start(function()
        \\  jig.tools.block{}
        \\end)
        \\jig.tools.wait_block{}
        \\return "exited"
    } });
    try testing.expect(!drain_out.is_error);
    try testing.expectEqualStrings("exited", drain_out.text);
    try testing.expectEqual(@as(u32, 3), blocker.started.load(.acquire));
    try testing.expectEqual(@as(u32, 3), blocker.aborted.load(.acquire));

    blocker.ready.reset();
    const err_drain_out = try execute(ctx, arena, .{ .script = .{ .value =
        \\local leaked = jig.async.start(function()
        \\  jig.tools.block{}
        \\end)
        \\jig.tools.wait_block{}
        \\error("top boom")
    } });
    try testing.expect(err_drain_out.is_error);
    try testing.expect(std.mem.find(u8, err_drain_out.text, "top boom") != null);
    try testing.expectEqual(@as(u32, 4), blocker.started.load(.acquire));
    try testing.expectEqual(@as(u32, 4), blocker.aborted.load(.acquire));

    const cap_out = try execute(ctx, arena, .{ .script = .{ .value =
        \\local tasks = {}
        \\for i = 1, 256 do
        \\  tasks[i] = jig.async.start(function() jig.time.sleep(10) end)
        \\end
        \\local ok, err = pcall(jig.async.start, function() end)
        \\assert(not ok and err:find("too many live tasks", 1, true), tostring(err))
        \\tasks[1]:cancel()
        \\local wok, werr = tasks[1]:wait()
        \\assert(wok == false and werr == "canceled")
        \\local extra = jig.async.start(function() return "fits" end)
        \\local eok, eval = extra:wait()
        \\assert(eok == true and eval == "fits")
        \\return "capped"
    } });
    try testing.expect(!cap_out.is_error);
    try testing.expectEqualStrings("capped", cap_out.text);
}

test "lua tool jig.async guards forged tags, LIFO cancel close, self-cancel, and deadlock" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    const ForgedBlock = struct {
        const Self = @This();
        ready: std.Io.Event = .unset,

        fn exec(tool: *const tools.Tool, ctx: tools.Context, call_arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            self.ready.set(ctx.env.io);
            const limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
            _ = ctx.call.abort.wait(ctx.env.io, limit);
            return tools.plainResult(call_arena, "aborted", true);
        }

        fn waitReady(tool: *const tools.Tool, ctx: tools.Context, call_arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            self.ready.waitUncancelable(ctx.env.io);
            return tools.plainResult(call_arena, "ready", false);
        }
    };
    var fb: ForgedBlock = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "block",
        .description = "Blocks until canceled.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &fb,
        .execute = ForgedBlock.exec,
    });
    try builder.register(.{
        .name = "wait_block",
        .description = "Waits for block.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &fb,
        .execute = ForgedBlock.waitReady,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };

    const safety = try execute(ctx, arena, .{ .script = .{ .value =
        \\local function try_leak(fn)
        \\  local co = coroutine.create(fn)
        \\  local ok, err = coroutine.resume(co)
        \\  assert(not ok and tostring(err):find("cannot wait here", 1, true), tostring(err))
        \\end
        \\try_leak(function() jig.time.sleep(1) end)
        \\try_leak(function() jig.tools.block{} end)
        \\try_leak(function() jig.models.text({ model = "fake/m", prompt = "x" }) end)
        \\assert(not pcall(jig.time.sleep, 0 / 0))
        \\assert(not pcall(jig.time.sleep, 1 / 0))
        \\assert(not pcall(jig.time.sleep, 1e300))
        \\
        \\local order = {}
        \\local post_ran = false
        \\local parent_t = jig.async.start(function()
        \\  local outer <close> = setmetatable({}, {
        \\    __close = function() order[#order + 1] = "outer" end,
        \\  })
        \\  local child <close> = jig.async.start(function()
        \\    local inner <close> = setmetatable({}, {
        \\      __close = function() order[#order + 1] = "inner" end,
        \\    })
        \\    jig.tools.block{}
        \\  end)
        \\  jig.tools.wait_block{}
        \\  jig.time.sleep(10)
        \\  post_ran = true
        \\end)
        \\jig.tools.wait_block{}
        \\parent_t:cancel()
        \\local pok, perr = parent_t:wait()
        \\assert(pok == false and perr == "canceled")
        \\assert(post_ran == false)
        \\assert(order[1] == "inner" and order[2] == "outer", table.concat(order, ","))
        \\
        \\local other = jig.async.start(function() jig.time.sleep(10) end)
        \\local self_t
        \\local gate = jig.async.start(function() jig.time.sleep(0.01) end)
        \\self_t = jig.async.start(function()
        \\  gate:wait()
        \\  self_t:cancel()
        \\  local ok1, e1 = pcall(function() return other:wait() end)
        \\  assert(not ok1 and tostring(e1):find("canceled", 1, true))
        \\  local ok2, e2 = pcall(function() return jig.async.waitany(other) end)
        \\  assert(not ok2 and tostring(e2):find("canceled", 1, true))
        \\  local ok3, e3 = pcall(function() return jig.async.start(function() end) end)
        \\  assert(not ok3 and tostring(e3):find("canceled", 1, true))
        \\  local ok4, e4 = pcall(function() return jig.time.sleep(10) end)
        \\  assert(not ok4 and tostring(e4):find("canceled", 1, true))
        \\end)
        \\local sok, serr = self_t:wait()
        \\assert(sok == false and serr == "canceled")
        \\other:cancel()
        \\other:wait()
        \\return "safe"
    } });
    try testing.expectEqualStrings("safe", safety.text);
    try testing.expect(!safety.is_error);

    const deadlock = try execute(ctx, arena, .{ .script = .{ .value =
        \\local closed = 0
        \\local gate = jig.async.start(function() jig.time.sleep(0.01) end)
        \\local a, b
        \\a = jig.async.start(function()
        \\  local g <close> = setmetatable({}, {
        \\    __close = function() closed = closed + 1; print("closed:" .. closed) end,
        \\  })
        \\  gate:wait()
        \\  return b:wait()
        \\end)
        \\b = jig.async.start(function()
        \\  local g <close> = setmetatable({}, {
        \\    __close = function() closed = closed + 1; print("closed:" .. closed) end,
        \\  })
        \\  gate:wait()
        \\  return a:wait()
        \\end)
        \\return a:wait()
    } });
    try testing.expect(deadlock.is_error);
    try testing.expect(std.mem.find(u8, deadlock.text, "deadlock: all tasks are waiting on each other") != null);
    try testing.expect(std.mem.find(u8, deadlock.text, "closed:2") != null);
}

/// A staged tool that yields two updates, continues once, and then returns
/// its arguments or fails.
const Stepping = struct {
    stages: std.atomic.Value(u32) = .init(0),

    fn tool(self: *Stepping) tools.Tool {
        return .{
            .name = "ns__step",
            .description = "Yields, and returns its arguments.",
            .parameters_json = "{}",
            .stage = stage,
            .ctx = self,
        };
    }

    fn stage(
        tool_self: *const tools.Tool,
        run: *staged.Run,
        _: tools.Context,
        arena: Allocator,
        args_json: []const u8,
        state_json: ?[]const u8,
    ) staged.Run.Error!staged.Stage {
        // lint-ignore: J011 -- the test sets the context of the tool
        const self: *Stepping = @ptrCast(@alignCast(tool_self.ctx.?));
        _ = self.stages.fetchAdd(1, .monotonic);
        if (state_json == null) {
            try run.yield(arena, .{ .content = .{ .text = "one" }, .details = .{ .text = "null" } });
            try run.yield(arena, .{ .progress = .{ .set = try .init(arena, &.{.{ .text = "half" }}) } });
            return .{ .continued = .{ .state = "1", .offer = .{ .content = .{ .text = "offer" } } } };
        }
        if (std.mem.find(u8, args_json, "fail") != null) return .{ .ended = .{ .failure = .{
            .content = .{ .text = "no luck" },
            .details = .{ .text = "{\"code\":2}" },
        } } };
        return .{ .ended = .{ .success = .{
            .content = .{ .json = .{ .text = args_json } },
            .details = .{ .text = "false" },
        } } };
    }
};

test "a script receives the updates, result, and error table of a staged tool" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    var stepping: Stepping = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(stepping.tool());
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &registry } };
    const cases = [_]struct { script: []const u8, text: []const u8 = "ok", stages: u32 = 2 }{
        .{ .script =
        \\local result, err, rest = jig.tools.ns.step({ a = 1 })
        \\assert(result.content.a == 1 and result.details == false and err == nil and rest == nil)
        \\return "ok"
        },
        .{ .script =
        \\local result, err = jig.tools.ns.step({ fail = true })
        \\assert(result == nil and err.details.code == 2 and "a " .. err == "a no luck")
        \\local ok, raised = pcall(function() return assert(result, err) end)
        \\assert(not ok and raised.details.code == 2)
        \\return "ok"
        },
        .{ .script =
        \\local seen = {}
        \\local result = jig.tools.ns.step({ a = 1 }, function(update) seen[#seen + 1] = update end)
        \\assert(#seen == 2 and seen[1].content == "one" and seen[1].details == jig.json.null)
        \\assert(seen[2].content == nil and seen[2].progress == "half" and result.content.a == 1)
        \\return "ok"
        },
        .{ .script =
        \\local result, err = jig.tools.ns.step({}, function(update)
        \\  local inner = jig.tools.ns.step({ a = 2 })
        \\  return { content = update.content, details = inner.content }
        \\end)
        \\assert(err == nil and result.content == "one" and result.details.a == 2)
        \\return "ok"
        , .stages = 3 },
        .{ .script =
        \\local ok, err = pcall(jig.tools.ns.step, {}, function() error("broken", 0) end)
        \\return err
        , .text = "broken", .stages = 1 },
        .{ .script =
        \\local ok, err = pcall(jig.tools.ns.step, {}, function() return "text" end)
        \\return err
        , .text = "the callback's result: a result must be a table", .stages = 1 },
        .{ .script =
        \\local results = jig.async.all(
        \\  function() return jig.tools.ns.step({ a = 1 }).content.a end,
        \\  function() return jig.tools.ns.step({ a = 2 }, function() end).content.a end)
        \\assert(results[1] == 1 and results[2] == 2)
        \\return "ok"
        , .stages = 4 },
    };
    for (cases) |case| {
        stepping = .{};
        const out = try execute(ctx, arena, .{ .script = .{ .value = case.script } });
        if (std.mem.find(u8, out.text, case.text) == null) try testing.expectEqualStrings(case.text, out.text);
        try testing.expect(!out.is_error);
        try testing.expectEqual(case.stages, stepping.stages.load(.monotonic));
    }
    const uncaught = try execute(ctx, arena, .{ .script = .{
        .value = "assert(jig.tools.ns.step({ fail = true }))",
    } });
    try testing.expect(uncaught.is_error);
    try testing.expect(std.mem.find(u8, uncaught.text, "no luck") != null);
}

test "a staged call past a limit of the script fails with an error table" {
    const cases = [_]struct {
        calls: u32 = 1,
        depth: u8 = 0,
        reason: []const u8,
    }{
        .{ .calls = 0, .reason = "tool call limit reached (0 calls per script)" },
        .{ .depth = max_nesting, .reason = "not run: tool call nesting limit reached" },
    };
    const calls = [_][]const u8{
        "local result, err = jig.tools.ns.step({})",
        "local result, err = jig.tools.ns.step({}, function() end)",
        \\local result, err
        \\jig.async.all(function() result, err = jig.tools.ns.step({}) end, function() end)
        ,
        \\local result, err
        \\jig.async.all(function() result, err = jig.tools.ns.step({}, function() end) end, function() end)
        ,
    };
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    for (cases) |case| {
        var stepping: Stepping = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(stepping.tool());
        const registry = builder.registry();
        var ctx = dir.context();
        ctx.env.lua.calls = case.calls;
        ctx.runtime = .{ .tools = .{ .registry = &registry, .depth = case.depth } };
        for (calls) |call| {
            const script = try arena.print(
                "{s}\nassert(result == nil and type(err) == 'table')\nreturn err.content",
                .{call},
            );
            const out = try execute(ctx, arena, .{ .script = .{ .value = script } });
            try testing.expectEqualStrings(case.reason, out.text);
        }
        try testing.expectEqual(0, stepping.stages.load(.monotonic));
    }
}

test "a staged call that a script cannot make fails with an error table" {
    const cases = [_]struct {
        deny: []const []const u8 = &.{},
        visibility: tools.Visibility = .both,
        reason: []const u8,
    }{
        .{ .deny = &.{"ns__step"}, .reason = "not run: this agent cannot use the tool" },
        .{ .visibility = .direct, .reason = "not run: tool is not available in lua" },
    };
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    for (cases) |case| {
        var stepping: Stepping = .{};
        var tool = stepping.tool();
        tool.visibility = case.visibility;
        var builder: Registry.Builder = try .init(arena);
        try builder.register(tool);
        const registry = builder.registry();
        var ctx = dir.context();
        ctx.runtime = .{ .tools = .{ .registry = &registry, .policy = .{ .deny = case.deny } } };
        const result = try executeNestedCall(ctx, arena, "1", "ns__step", "{}");
        const ended = result.ended orelse return error.TestUnexpectedResult;
        const reason = ended.completed.outcome.failure.content orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(case.reason, reason.text);
        try testing.expectEqual(0, stepping.stages.load(.monotonic));
    }
}
