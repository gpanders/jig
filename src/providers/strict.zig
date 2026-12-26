//! Transforms JSON Schema tool definitions for provider strict mode and strips
//! synthesized null arguments produced by OpenAI strict schemas.

const std = @import("std");
const ObjectMap = std.json.ObjectMap;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const Mode = enum {
    openai,
    anthropic,
};

pub const Transformed = struct {
    json: []const u8,
    optional_params: usize,
};

/// Anthropic's grammar compiler caps total optional parameters across all
/// `strict: true` tools in a single request at 24.
pub const anthropic_max_optional_params: usize = 24;

/// Anthropic rejects a request with more `strict: true` tools than this.
pub const anthropic_max_strict_tools: usize = 20;

const max_depth: usize = 32;

const unsupported_keywords = [_][]const u8{
    "$ref",
    "$defs",
    "definitions",
    "patternProperties",
    "oneOf",
    "allOf",
    "not",
    "if",
    "then",
    "else",
    "dependentSchemas",
    "dependentRequired",
};

const anthropic_stripped_keywords = [_][]const u8{
    "minimum",
    "maximum",
    "exclusiveMinimum",
    "exclusiveMaximum",
    "multipleOf",
    "maxLength",
    "maxItems",
};

/// Transforms `raw_schema_json` into strict-mode form for `mode`, or returns
/// null when the schema uses constructs incompatible with strict mode (such as
/// open free-form objects or unsupported combinators).
pub fn transform(arena: Allocator, raw_schema_json: []const u8, mode: Mode) Allocator.Error!?Transformed {
    var root = std.json.parseFromSliceLeaky(Value, arena, raw_schema_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!isObjectSchema(root)) return null;
    if (root.object.contains("anyOf")) return null;
    var optional_params: usize = 0;
    if (!try transformNode(arena, &root, mode, 0, &optional_params)) return null;
    return .{
        .json = try std.json.Stringify.valueAlloc(arena, root, .{}),
        .optional_params = optional_params,
    };
}

/// Returns `raw_schema_json` in the form that a provider with `mode` enforces
/// on a reply's text, or null when the provider cannot enforce it.
pub fn outputSchema(arena: Allocator, raw_schema_json: []const u8, mode: Mode) Allocator.Error!?[]const u8 {
    const result = try transform(arena, raw_schema_json, mode) orelse return null;
    if (mode == .anthropic and result.optional_params > anthropic_max_optional_params) return null;
    return result.json;
}

/// Selects strict schemas for Anthropic within `anthropic_max_optional_params`
/// and `anthropic_max_strict_tools`, prioritizing tools with the fewest
/// optional parameters (ties broken by input order). Returned entries are
/// parallel to `schemas`. A null entry keeps the tool non-strict.
pub fn selectAnthropic(
    arena: Allocator,
    schemas: []const []const u8,
) Allocator.Error![]?[]const u8 {
    const Candidate = struct {
        index: usize,
        json: []const u8,
        optional_params: usize,
    };
    const chosen = try arena.alloc(?[]const u8, schemas.len);
    @memset(chosen, null);
    var candidates: std.ArrayList(Candidate) = .empty;
    for (schemas, 0..) |raw, index| {
        const result = try transform(arena, raw, .anthropic) orelse continue;
        try candidates.append(arena, .{
            .index = index,
            .json = result.json,
            .optional_params = result.optional_params,
        });
    }
    std.sort.heap(Candidate, candidates.items, {}, struct {
        fn lessThan(_: void, a: Candidate, b: Candidate) bool {
            if (a.optional_params != b.optional_params) return a.optional_params < b.optional_params;
            return a.index < b.index;
        }
    }.lessThan);
    var used: usize = 0;
    var strict_count: usize = 0;
    for (candidates.items) |cand| {
        if (strict_count == anthropic_max_strict_tools) break;
        if (used + cand.optional_params > anthropic_max_optional_params) continue;
        used += cand.optional_params;
        chosen[cand.index] = cand.json;
        strict_count += 1;
    }
    return chosen;
}

fn isObjectSchema(node: Value) bool {
    if (node != .object) return false;
    const t = node.object.get("type") orelse return false;
    return t == .string and std.mem.eql(u8, t.string, "object");
}

fn transformNode(
    arena: Allocator,
    node: *Value,
    mode: Mode,
    depth: usize,
    optional_params: *usize,
) Allocator.Error!bool {
    if (depth >= max_depth) return false;
    if (node.* != .object) return false;
    const map = &node.object;

    for (unsupported_keywords) |kw| {
        if (map.contains(kw)) return false;
    }

    if (map.getPtr("anyOf")) |branches| {
        if (branches.* != .array or branches.array.items.len == 0) return false;
        for (branches.array.items) |*branch| {
            if (!try transformNode(arena, branch, mode, depth + 1, optional_params)) return false;
        }
        return true;
    }

    const kind = map.get("type") orelse return false;
    if (kind == .string) {
        if (std.mem.eql(u8, kind.string, "object")) {
            return transformObject(arena, map, mode, depth, optional_params);
        }
        if (std.mem.eql(u8, kind.string, "array")) {
            return transformArray(arena, map, mode, depth, optional_params);
        }
        if (mode == .anthropic) stripAnthropicConstraints(map);
        return true;
    }
    if (kind == .array) {
        if (kind.array.items.len == 0) return false;
        var has_object = false;
        var has_array = false;
        for (kind.array.items) |item| {
            if (item != .string) return false;
            if (std.mem.eql(u8, item.string, "object")) has_object = true;
            if (std.mem.eql(u8, item.string, "array")) has_array = true;
        }
        if (has_object) {
            if (!try transformObject(arena, map, mode, depth, optional_params)) return false;
        }
        if (has_array) {
            if (!try transformArray(arena, map, mode, depth, optional_params)) return false;
        }
        if (mode == .anthropic) stripAnthropicConstraints(map);
        return true;
    }
    return false;
}

fn transformObject(
    arena: Allocator,
    map: *ObjectMap,
    mode: Mode,
    depth: usize,
    optional_params: *usize,
) Allocator.Error!bool {
    if (map.get("additionalProperties")) |ap| {
        if (ap != .bool or ap.bool) return false;
    }
    const check_props = map.get("properties") orelse return false;
    if (check_props != .object) return false;
    try map.put(arena, "additionalProperties", .{ .bool = false });

    var required_set: std.StringHashMapUnmanaged(void) = .empty;
    if (map.get("required")) |req| {
        if (req != .array) return false;
        for (req.array.items) |item| {
            if (item != .string) return false;
            try required_set.put(arena, item.string, {});
        }
    }

    const props = map.getPtr("properties").?;
    var all_required: std.json.Array = .init(arena);
    var it = props.object.iterator();
    while (it.next()) |entry| {
        if (!try transformNode(arena, entry.value_ptr, mode, depth + 1, optional_params)) return false;
        if (mode == .openai) {
            try all_required.append(.{ .string = entry.key_ptr.* });
            if (!required_set.contains(entry.key_ptr.*)) {
                if (!try makeNullable(arena, entry.value_ptr)) return false;
            }
        } else if (!required_set.contains(entry.key_ptr.*)) {
            optional_params.* += 1;
        }
    }
    if (mode == .openai) {
        try map.put(arena, "required", .{ .array = all_required });
    }
    return true;
}

fn transformArray(
    arena: Allocator,
    map: *ObjectMap,
    mode: Mode,
    depth: usize,
    optional_params: *usize,
) Allocator.Error!bool {
    const items = map.getPtr("items") orelse return false;
    if (!try transformNode(arena, items, mode, depth + 1, optional_params)) return false;
    if (mode == .anthropic) {
        stripAnthropicConstraints(map);
        if (map.get("minItems")) |min_items| {
            if (min_items == .integer and min_items.integer > 1) {
                _ = map.orderedRemove("minItems");
            }
        }
    }
    return true;
}

fn stripAnthropicConstraints(map: *ObjectMap) void {
    for (anthropic_stripped_keywords) |kw| {
        _ = map.orderedRemove(kw);
    }
}

fn makeNullable(arena: Allocator, node: *Value) Allocator.Error!bool {
    if (node.* != .object) return false;
    const map = &node.object;
    if (map.getPtr("anyOf")) |branches| {
        if (branches.* != .array) return false;
        for (branches.array.items) |branch| {
            if (allowsNull(branch, 0)) return true;
        }
        var null_obj: ObjectMap = .empty;
        try null_obj.put(arena, "type", .{ .string = "null" });
        try branches.array.append(.{ .object = null_obj });
        return true;
    }
    if (map.contains("const")) {
        if (map.get("const").? == .null) return true;
        var branches: std.json.Array = .init(arena);
        try branches.append(node.*);
        var null_obj: ObjectMap = .empty;
        try null_obj.put(arena, "type", .{ .string = "null" });
        try branches.append(.{ .object = null_obj });
        var wrapper: ObjectMap = .empty;
        try wrapper.put(arena, "anyOf", .{ .array = branches });
        node.* = .{ .object = wrapper };
        return true;
    }
    if (map.getPtr("enum")) |values| {
        if (values.* != .array) return false;
        var has_null = false;
        for (values.array.items) |item| {
            if (item == .null) {
                has_null = true;
                break;
            }
        }
        if (!has_null) try values.array.append(.null);
    }
    const kind = map.getPtr("type") orelse return false;
    if (typeHasNull(kind.*)) return true;
    if (kind.* == .string) {
        var types: std.json.Array = .init(arena);
        try types.append(.{ .string = kind.string });
        try types.append(.{ .string = "null" });
        kind.* = .{ .array = types };
        return true;
    }
    if (kind.* == .array) {
        try kind.array.append(.{ .string = "null" });
        return true;
    }
    return false;
}

fn typeHasNull(kind: Value) bool {
    if (kind == .string) return std.mem.eql(u8, kind.string, "null");
    if (kind == .array) {
        for (kind.array.items) |item| {
            if (item == .string and std.mem.eql(u8, item.string, "null")) return true;
        }
    }
    return false;
}

fn allowsNull(schema_node: Value, depth: usize) bool {
    if (depth >= max_depth or schema_node != .object) return true;
    if (schema_node.object.get("anyOf")) |branches| {
        if (branches == .array) {
            for (branches.array.items) |branch| {
                if (allowsNull(branch, depth + 1)) return true;
            }
        }
        return false;
    }
    if (schema_node.object.get("const")) |val| return val == .null;
    const kind = schema_node.object.get("type") orelse return true;
    return typeHasNull(kind);
}

/// Removes object properties whose value is JSON `null` when the original
/// schema did not allow `null` for that property. Leaves malformed inputs
/// unchanged.
pub fn stripNulls(arena: Allocator, raw_schema_json: []const u8, args_json: []const u8) Allocator.Error![]const u8 {
    if (std.mem.find(u8, args_json, "null") == null) return args_json;
    const schema_root = std.json.parseFromSliceLeaky(Value, arena, raw_schema_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return args_json,
    };
    var args_root = std.json.parseFromSliceLeaky(Value, arena, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return args_json,
    };
    if (!try stripValue(arena, schema_root, &args_root, 0)) return args_json;
    return std.json.Stringify.valueAlloc(arena, args_root, .{});
}

fn stripValue(arena: Allocator, schema_node: Value, value: *Value, depth: usize) Allocator.Error!bool {
    if (depth >= max_depth or schema_node != .object) return false;
    if (schema_node.object.get("anyOf")) |branches| {
        if (branches != .array) return false;
        var branch_changed = false;
        for (branches.array.items) |branch| {
            if (try stripValue(arena, branch, value, depth + 1)) branch_changed = true;
        }
        return branch_changed;
    }
    var changed = false;
    switch (value.*) {
        .object => |*obj| {
            const props = schema_node.object.get("properties") orelse return false;
            if (props != .object) return false;
            var remove_keys: std.ArrayList([]const u8) = .empty;
            var it = obj.iterator();
            while (it.next()) |entry| {
                const prop_schema = props.object.get(entry.key_ptr.*) orelse continue;
                if (entry.value_ptr.* == .null and !allowsNull(prop_schema, depth + 1)) {
                    try remove_keys.append(arena, entry.key_ptr.*);
                } else if (try stripValue(arena, prop_schema, entry.value_ptr, depth + 1)) {
                    changed = true;
                }
            }
            for (remove_keys.items) |key| {
                _ = obj.orderedRemove(key);
                changed = true;
            }
        },
        .array => |*arr| {
            const items = schema_node.object.get("items") orelse return false;
            for (arr.items) |*item| {
                if (try stripValue(arena, items, item, depth + 1)) changed = true;
            }
        },
        else => {},
    }
    return changed;
}

const testing = std.testing;

test "openai strict transform closes objects, requires all properties, and makes optional fields nullable" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        \\{"type":"object","properties":{"path":{"type":"string","minLength":1},
        \\"offset":{"type":"integer","minimum":1},
        \\"target":{"anyOf":[{"type":"integer"},{"type":"array","items":{"type":"integer"}}]}},
        \\"required":["path"]}
    ;
    const strict_json = (try transform(arena, raw, .openai)).?.json;
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, strict_json, .{});
    const root = parsed.object;
    try testing.expectEqual(false, root.get("additionalProperties").?.bool);
    const req = root.get("required").?.array.items;
    try testing.expectEqual(@as(usize, 3), req.len);
    try testing.expectEqualStrings("path", req[0].string);
    try testing.expectEqualStrings("offset", req[1].string);
    try testing.expectEqualStrings("target", req[2].string);

    const props = root.get("properties").?.object;
    try testing.expectEqualStrings("string", props.get("path").?.object.get("type").?.string);
    const offset_type = props.get("offset").?.object.get("type").?.array.items;
    try testing.expectEqualStrings("integer", offset_type[0].string);
    try testing.expectEqualStrings("null", offset_type[1].string);
    try testing.expectEqual(@as(i64, 1), props.get("offset").?.object.get("minimum").?.integer);
    const target_any = props.get("target").?.object.get("anyOf").?.array.items;
    try testing.expectEqual(@as(usize, 3), target_any.len);
    try testing.expectEqualStrings("null", target_any[2].object.get("type").?.string);
}

test "anthropic strict transform closes objects, preserves required, and strips unsupported numeric bounds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        \\{"type":"object","properties":{"path":{"type":"string","minLength":1},
        \\"offset":{"type":"integer","minimum":1,"maximum":100},
        \\"items":{"type":"array","items":{"type":"object","properties":{"old":{"type":"string"}}},"minItems":2}},
        \\"required":["path"]}
    ;
    const strict_res = (try transform(arena, raw, .anthropic)).?;
    try testing.expectEqual(@as(usize, 3), strict_res.optional_params);
    const strict_json = strict_res.json;
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, strict_json, .{});
    const root = parsed.object;
    try testing.expectEqual(false, root.get("additionalProperties").?.bool);
    try testing.expectEqual(@as(usize, 1), root.get("required").?.array.items.len);

    const props = root.get("properties").?.object;
    try testing.expectEqual(@as(i64, 1), props.get("path").?.object.get("minLength").?.integer);
    const offset = props.get("offset").?.object;
    try testing.expectEqualStrings("integer", offset.get("type").?.string);
    try testing.expect(offset.get("minimum") == null);
    try testing.expect(offset.get("maximum") == null);
    const arr = props.get("items").?.object;
    try testing.expect(arr.get("minItems") == null);
    try testing.expectEqual(false, arr.get("items").?.object.get("additionalProperties").?.bool);
}

test "strict transform returns null for open objects and unsupported keywords" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(@as(?Transformed, null), try transform(arena, "{}", .openai));
    try testing.expectEqual(@as(?Transformed, null), try transform(arena, "{\"type\":\"object\"}", .openai));
    try testing.expectEqual(
        @as(?Transformed, null),
        try transform(
            arena,
            "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"}},\"additionalProperties\":true}",
            .anthropic,
        ),
    );
    try testing.expectEqual(
        @as(?Transformed, null),
        try transform(arena, "{\"type\":\"object\",\"properties\":{\"meta\":{\"type\":\"object\"}}}", .openai),
    );
    try testing.expectEqual(
        @as(?Transformed, null),
        try transform(arena, "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":[]}}}", .openai),
    );
}

test "openai strict transform makes optional enum and const fields nullable" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        \\{"type":"object","properties":{"level":{"type":"string","enum":["info","warn"]},
        \\"tag":{"type":"string","const":"v1"}},"required":[]}
    ;
    const strict_json = (try transform(arena, raw, .openai)).?.json;
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, strict_json, .{});
    const props = parsed.object.get("properties").?.object;

    const level = props.get("level").?.object;
    const level_types = level.get("type").?.array.items;
    try testing.expectEqualStrings("string", level_types[0].string);
    try testing.expectEqualStrings("null", level_types[1].string);
    const level_enum = level.get("enum").?.array.items;
    try testing.expectEqual(@as(usize, 3), level_enum.len);
    try testing.expect(level_enum[2] == .null);

    const tag_any = props.get("tag").?.object.get("anyOf").?.array.items;
    try testing.expectEqual(@as(usize, 2), tag_any.len);
    try testing.expectEqualStrings("v1", tag_any[0].object.get("const").?.string);
    try testing.expectEqualStrings("null", tag_any[1].object.get("type").?.string);
}

test "stripNulls recurses into anyOf branches and keeps explicitly nullable anyOf values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        \\{"type":"object","properties":{
        \\"target":{"anyOf":[{"type":"string"},
        \\{"type":"object","properties":{"path":{"type":"string"},"line":{"type":"integer"}},"required":["path"]}]},
        \\"maybe":{"anyOf":[{"type":["string","null"]},{"type":"integer"}]}
        \\},"required":["target"]}
    ;
    const args = "{\"target\":{\"path\":\"a.zig\",\"line\":null},\"maybe\":null}";
    const cleaned = try stripNulls(arena, raw, args);
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, cleaned, .{});
    const target = parsed.object.get("target").?.object;
    try testing.expectEqualStrings("a.zig", target.get("path").?.string);
    try testing.expect(target.get("line") == null);
    try testing.expect(parsed.object.get("maybe").? == .null);
}

test "selectAnthropic caps total optional parameters across strict tools at 24" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const heavy =
        \\{"type":"object","properties":{"a":{"type":"string"},"b":{"type":"string"},"c":{"type":"string"},
        \\"d":{"type":"string"},"e":{"type":"string"},"f":{"type":"string"},"g":{"type":"string"},
        \\"h":{"type":"string"},"i":{"type":"string"},"j":{"type":"string"},"k":{"type":"string"},
        \\"l":{"type":"string"},"m":{"type":"string"},"n":{"type":"string"},"o":{"type":"string"}}}
    ;
    const medium =
        \\{"type":"object","properties":{"a":{"type":"string"},"b":{"type":"string"},"c":{"type":"string"},
        \\"d":{"type":"string"},"e":{"type":"string"},"f":{"type":"string"},"g":{"type":"string"},
        \\"h":{"type":"string"},"i":{"type":"string"},"j":{"type":"string"},"k":{"type":"string"},
        \\"l":{"type":"string"}}}
    ;
    const zero =
        \\{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}
    ;

    const selected = try selectAnthropic(arena, &.{ heavy, medium, medium, zero });
    try testing.expect(selected[0] == null);
    try testing.expect(selected[1] != null);
    try testing.expect(selected[2] != null);
    try testing.expect(selected[3] != null);
}

test "selectAnthropic makes at most 20 tools strict, those with the fewest optional parameters" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const optional =
        \\{"type":"object","properties":{"path":{"type":"string"}}}
    ;
    const required =
        \\{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}
    ;
    var schemas: [25][]const u8 = @splat(required);
    schemas[0] = optional;
    const selected = try selectAnthropic(arena, &schemas);
    try testing.expect(selected[0] == null);
    for (selected[1..21]) |schema| try testing.expect(schema != null);
    for (selected[21..]) |schema| try testing.expect(schema == null);
}

test "stripNulls removes synthesized nulls while keeping explicitly nullable fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        \\{"type":"object","properties":{"path":{"type":"string"},"limit":{"type":"integer"},
        \\"note":{"type":["string","null"]},
        \\"edits":{"type":"array","items":{"type":"object","properties":{
        \\"old":{"type":"string"},"new":{"type":"string"},"opt":{"type":"integer"}}}}},
        \\"required":["path"]}
    ;
    const args =
        \\{"path":"a.zig","limit":null,"note":null,"edits":[{"old":"x","new":"y","opt":null}]}
    ;
    const cleaned = try stripNulls(arena, raw, args);
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, cleaned, .{});
    const obj = parsed.object;
    try testing.expectEqualStrings("a.zig", obj.get("path").?.string);
    try testing.expect(obj.get("limit") == null);
    try testing.expect(obj.get("note").? == .null);
    const edit = obj.get("edits").?.array.items[0].object;
    try testing.expectEqualStrings("x", edit.get("old").?.string);
    try testing.expect(edit.get("opt") == null);
}

test "outputSchema rejects root anyOf and Anthropic schemas past optional limit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root_any_of =
        \\{"type":"object","anyOf":[{"type":"object","properties":{"a":{"type":"string"}},"required":["a"]}]}
    ;
    try testing.expectEqual(null, try outputSchema(arena, root_any_of, .openai));
    try testing.expectEqual(null, try outputSchema(arena, root_any_of, .anthropic));

    var many_optional: std.Io.Writer.Allocating = .init(arena);
    try many_optional.writer.writeAll("{\"type\":\"object\",\"properties\":{");
    for (0..anthropic_max_optional_params + 1) |i| {
        if (i > 0) try many_optional.writer.writeByte(',');
        try many_optional.writer.print("\"p{d}\":{{\"type\":\"string\"}}", .{i});
    }
    try many_optional.writer.writeAll("}}");
    try testing.expect(try outputSchema(arena, many_optional.written(), .openai) != null);
    try testing.expectEqual(null, try outputSchema(arena, many_optional.written(), .anthropic));
}
