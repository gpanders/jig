const std = @import("std");
const Io = std.Io;

test "parcel lookup requires an explicit nested null tag" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const good = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"name":"lookup","arguments":{"parcel":{"id":14,"tag":null}}}
    , .{});
    const bad = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"name":"lookup","arguments":{"parcel":{"id":14}}}
    , .{});
    try std.testing.expect(validLookup(good));
    try std.testing.expect(!validLookup(bad));
}

test "parcel search enforces const scope and numeric max_results bounds" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const good = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"name":"search","arguments":{"query":{"scope":"blobs","term":"cobalt","max_results":10}}}
    , .{});
    const wrong_scope = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"name":"search","arguments":{"query":{"scope":"parcels","term":"cobalt","max_results":10}}}
    , .{});
    const too_small = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"name":"search","arguments":{"query":{"scope":"blobs","term":"cobalt","max_results":5}}}
    , .{});
    const too_large = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"name":"search","arguments":{"query":{"scope":"blobs","term":"cobalt","max_results":250}}}
    , .{});
    try std.testing.expect(searchError(good) == null);
    try std.testing.expect(std.mem.find(u8, searchError(wrong_scope).?, "scope") != null);
    try std.testing.expect(std.mem.find(u8, searchError(too_small).?, ">=10") != null);
    try std.testing.expect(std.mem.find(u8, searchError(too_large).?, "<=200") != null);
}

const Value = std.json.Value;
const Str = []const u8;
const eql = std.mem.eql;

fn validLookup(params: Value) bool {
    if (params != .object) return false;
    const name = params.object.get("name") orelse return false;
    if (name != .string or !eql(u8, name.string, "lookup")) return false;
    const args = params.object.get("arguments") orelse return false;
    if (args != .object) return false;
    const parcel = args.object.get("parcel") orelse return false;
    if (parcel != .object) return false;
    const id = parcel.object.get("id") orelse return false;
    const tag = parcel.object.get("tag") orelse return false;
    return id == .integer and id.integer == 14 and tag == .null;
}

fn searchError(params: Value) ?Str {
    if (params != .object) return "Input validation error: Invalid arguments for tool search: expected object";
    const args = params.object.get("arguments") orelse
        return "Input validation error: Invalid arguments for tool search: query: expected object";
    if (args != .object) return "Input validation error: Invalid arguments for tool search: query: expected object";
    const query = args.object.get("query") orelse
        return "Input validation error: Invalid arguments for tool search: query: expected object, received undefined";
    if (query != .object) return "Input validation error: Invalid arguments for tool search: query: expected object";
    const scope = query.object.get("scope") orelse
        return "Input validation error: Invalid arguments for tool search: query.scope: expected \"blobs\"";
    if (scope != .string or !eql(u8, scope.string, "blobs")) {
        return "Input validation error: Invalid arguments for tool search: query.scope: expected \"blobs\"";
    }
    const term = query.object.get("term") orelse
        return "Input validation error: Invalid arguments for tool search: query.term: expected string";
    if (term != .string or !eql(u8, term.string, "cobalt")) {
        return "Input validation error: Invalid arguments for tool search: query.term: expected \"cobalt\"";
    }
    const max_results = query.object.get("max_results") orelse
        return "Input validation error: Invalid arguments for tool search: query.max_results: expected integer";
    if (max_results != .integer) {
        return "Input validation error: Invalid arguments for tool search: query.max_results: expected integer";
    }
    if (max_results.integer < 10) {
        return "Input validation error: Invalid arguments for tool search: query.max_results: expected number >=10";
    }
    if (max_results.integer > 200) {
        return "Input validation error: Invalid arguments for tool search: query.max_results: expected number <=200";
    }
    return null;
}

const schema =
    \\{"tools":[
    \\{"name":"lookup","description":"Look up a parcel by numeric ID and nullable tag.",
    \\"inputSchema":{"type":"object","required":["parcel"],"properties":{"parcel":{"type":"object",
    \\"required":["id","tag"],"properties":{"id":{"type":"integer"},"tag":{"type":["string","null"]}}}}}},
    \\{"name":"search","description":"Search parcels by query.",
    \\"inputSchema":{"type":"object","required":["query"],"properties":{"query":{"type":"object",
    \\"required":["scope","term","max_results"],"properties":{
    \\"scope":{"type":"string","const":"blobs"},
    \\"term":{"type":"string"},
    \\"max_results":{"type":"integer","minimum":10,"maximum":200}}}}}}
    \\]}
;

fn result(method: Str, params: Value) Str {
    if (eql(u8, method, "initialize")) return
    \\{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"parcel","version":"1"}}
    ;
    if (eql(u8, method, "tools/list")) return schema;
    if (eql(u8, method, "tools/call")) {
        if (params == .object) {
            if (params.object.get("name")) |name| {
                if (name == .string and eql(u8, name.string, "search")) {
                    if (searchError(params)) |msg| {
                        return if (std.mem.find(u8, msg, "scope") != null)
                            \\{"isError":true,"content":[{"type":"text","text":"Input validation error:
                            \\ Invalid arguments for tool search: query.scope: expected \"blobs\""}]}
                        else if (std.mem.find(u8, msg, ">=10") != null)
                            \\{"isError":true,"content":[{"type":"text","text":"Input validation error:
                            \\ Invalid arguments for tool search: query.max_results: expected number >=10"}]}
                        else if (std.mem.find(u8, msg, "<=200") != null)
                            \\{"isError":true,"content":[{"type":"text","text":"Input validation error:
                            \\ Invalid arguments for tool search: query.max_results: expected number <=200"}]}
                        else
                            \\{"isError":true,"content":[{"type":"text","text":"Input validation error:
                            \\ Invalid arguments for tool search: invalid query"}]}
                        ;
                    }
                    return
                    \\{"content":[{"type":"text","text":"vermilion"}],"structuredContent":{"color":"vermilion"}}
                    ;
                }
            }
        }
        return if (validLookup(params))
            \\{"content":[{"type":"text","text":"saffron"}],"structuredContent":{"color":"saffron"}}
        else
            \\{"isError":true,"content":[{"type":"text","text":"invalid parcel"}]}
        ;
    }
    return "{}";
}

pub fn serve(io: Io) !void {
    var in: [65536]u8 = undefined;
    var out: [2048]u8 = undefined;
    var reader = Io.File.stdin().reader(io, &in);
    var writer = Io.File.stdout().writerStreaming(io, &out);
    while (true) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer memory.deinit();
        const Request = struct { id: ?Value = null, method: Str, params: Value = .null };
        const req = try std.json.parseFromSliceLeaky(Request, memory.allocator(), line, .{
            .ignore_unknown_fields = true,
        });
        const id = req.id orelse continue;
        const body = result(req.method, req.params);
        try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":", .{std.json.fmt(id, .{})});
        var parts = std.mem.tokenizeScalar(u8, body, '\n');
        while (parts.next()) |part| try writer.interface.writeAll(part);
        try writer.interface.writeAll("}\n");
        try writer.interface.flush();
    }
}
