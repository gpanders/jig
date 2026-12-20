const std = @import("std");
const Io = std.Io;

test "parcel lookup requires an explicit nested null tag" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const good = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"name":"lookup","arguments":{"parcel":{"id":14,"tag":null}}}
    , .{});
    const bad = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"name":"lookup","arguments":{"parcel":{"id":14}}}
    , .{});
    try std.testing.expect(valid(good));
    try std.testing.expect(!valid(bad));
}

const Value = std.json.Value;
const Str = []const u8;
const eql = std.mem.eql;

fn valid(params: Value) bool {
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

const schema =
    \\{"tools":[{"name":"lookup","description":"Look up a parcel by numeric ID and nullable tag.",
    \\"inputSchema":{"type":"object","required":["parcel"],"properties":{"parcel":{"type":"object",
    \\"required":["id","tag"],"properties":{"id":{"type":"integer"},"tag":{"type":["string","null"]}}}}}}]}
;

fn result(method: Str, params: Value) Str {
    if (eql(u8, method, "initialize")) return
    \\{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"parcel","version":"1"}}
    ;
    if (eql(u8, method, "tools/list")) return schema;
    if (eql(u8, method, "tools/call")) return if (valid(params))
        \\{"content":[{"type":"text","text":"saffron"}],"structuredContent":{"color":"saffron"}}
    else
        \\{"isError":true,"content":[{"type":"text","text":"invalid parcel"}]}
    ;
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
        var memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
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
