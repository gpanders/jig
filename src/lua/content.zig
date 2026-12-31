//! Images in Lua, and the `jig.content` table.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const CountingAllocator = @import("../base/CountingAllocator.zig");
const content = @import("../protocol/content.zig");
const lua = @import("lua.zig");
const c = lua.c;
const State = lua.State;
const Vm = lua.Vm;
const parts = @import("parts.zig");

/// An immutable image whose bytes are a Lua string.
pub const Media = struct {
    mime: []const u8,
    /// Valid while the userdata exists.
    bytes: []const u8,

    const meta = "jig.Media";

    const Box = struct { mime: []const u8 };

    /// Replaces the string on top of the stack with an image of its bytes.
    /// Leaves the stack as it was and returns false for an unsupported format.
    pub fn wrap(state: State) bool {
        const bytes = lua.string(state, -1) orelse return false;
        const mime = content.imageType(bytes) orelse return false;
        const box: *Box = @ptrCast(@alignCast(c.lua_newuserdatauv(state, @sizeOf(Box), 1)));
        box.* = .{ .mime = mime };
        c.lua_rotate(state, -2, 1);
        _ = c.lua_setiuservalue(state, -2, 1);
        if (c.luaL_newmetatable(state, meta) != 0) {
            setFunctions(state, .{
                .{ "__index", index },
                .{ "__newindex", refuseAssignment },
                .{ "__tostring", toString },
            });
            c.lua_pushboolean(state, 0);
            c.lua_setfield(state, -2, "__metatable");
        }
        _ = c.lua_setmetatable(state, -2);
        Vm.of(state).holds_binary = true;
        return true;
    }

    /// Pushes the image in Base64 `data`. Pushes nothing and returns false if
    /// `data` is not a supported image. Raises when the binary budget is used up.
    pub fn pushBase64(state: State, data: []const u8) bool {
        c.luaL_checkstack(state, 4, "not enough stack space for an image");
        if (!Vm.of(state).pushBase64(state, data)) return false;
        if (wrap(state)) return true;
        c.lua_settop(state, -2);
        return false;
    }

    pub fn at(state: State, position: c_int) ?Media {
        const box: *const Box = @ptrCast(@alignCast(c.luaL_testudata(state, position, meta) orelse return null));
        _ = c.lua_getiuservalue(state, position, 1);
        defer c.lua_settop(state, -2);
        return .{ .mime = box.mime, .bytes = lua.string(state, -1) orelse return null };
    }

    /// The image with its bytes in Base64.
    pub fn image(self: Media, arena: Allocator) Allocator.Error!content.Image {
        const encoder = std.base64.standard.Encoder;
        const data = try arena.alloc(u8, encoder.calcSize(self.bytes.len));
        return .{ .media_type = self.mime, .data = encoder.encode(data, self.bytes) };
    }

    /// The image with its bytes in Base64, in the arena of `reader`. Raises
    /// when the images that `reader` read hold more bytes than the VM can.
    pub fn read(self: Media, reader: *lua.Reader) content.Image {
        const limit = Vm.of(reader.state).limit;
        reader.image_bytes +|= self.bytes.len;
        if (reader.image_bytes > limit) reader.fail("the images hold more than {d} bytes", .{limit});
        return self.image(reader.arena) catch lua.outOfMemory(reader.state);
    }

    fn index(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self = at(state, 1) orelse return 0;
        const key = if (c.lua_type(state, 2) == c.LUA_TSTRING) lua.string(state, 2) orelse "" else "";
        const Field = enum { kind, mime, size, bytes };
        switch (std.meta.stringToEnum(Field, key) orelse return 0) {
            .kind => lua.pushString(state, "image"),
            .mime => lua.pushString(state, self.mime),
            .size => c.lua_pushinteger(state, @intCast(self.bytes.len)),
            .bytes => c.lua_pushcclosure(state, pushBytes, 0),
        }
        return 1;
    }

    fn pushBytes(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        _ = c.luaL_checkudata(state, 1, meta);
        _ = c.lua_getiuservalue(state, 1, 1);
        return 1;
    }

    fn refuseAssignment(state_or_null: ?State) callconv(.c) c_int {
        return lua.raise(state_or_null orelse return 0, "jig.Media is read-only", .{});
    }

    fn toString(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self = at(state, 1) orelse return 0;
        self.pushDescription(state);
        return 1;
    }

    /// Pushes the type and size, such as `[image/png, 14 bytes]`.
    fn pushDescription(self: Media, state: State) void {
        var buffer: [64]u8 = undefined;
        const text = std.mem.print(&buffer, "[{s}, {d} bytes]", .{ self.mime, self.bytes.len }) catch "[image]";
        lua.pushString(state, text);
    }
};

/// Why the value at `index` has no JSON form, or null for a value of another type.
pub fn noJsonForm(state: State, index: c_int) ?[]const u8 {
    return if (c.luaL_testudata(state, index, Media.meta) != null) Media.meta ++ " has no JSON form" else null;
}

/// The functions of the `jig.content` table.
pub const functions = .{
    .{ "image", newImage },
};

/// Pushes a `jig.content` table.
pub fn pushTable(state: State) void {
    c.lua_createtable(state, 0, functions.len);
    setFunctions(state, functions);
}

fn setFunctions(state: State, comptime entries: anytype) void {
    inline for (entries) |entry| {
        c.lua_pushcclosure(state, entry[1], 0);
        c.lua_setfield(state, -2, entry[0]);
    }
}

fn newImage(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    c.luaL_checktype(state, 1, c.LUA_TSTRING);
    c.lua_settop(state, 1);
    if (!Media.wrap(state)) {
        return lua.raise(state, "jig.content.image: the bytes are not a PNG, JPEG, GIF, or WebP image", .{});
    }
    return 1;
}

const testing = std.testing;

const png = "\x89PNG\r\n\x1a\n\x00\xff";
const png_base64 = "iVBORw0KGgoA/w==";

/// The bytes that one decoded `png` takes from the binary budget.
const png_cost = png.len + 1;

fn installTable(vm: *Vm, _: *Vm) void {
    pushTable(vm.state);
    c.lua_setglobal(vm.state, "content");
    lua.pushJsonTable(vm.state);
    c.lua_setglobal(vm.state, "json");
    lua.pushString(vm.state, png);
    c.lua_setglobal(vm.state, "png");
}

/// Runs `source` in an extension VM and in a script VM.
fn runInBoth(io: Io, source: []const u8) !void {
    for ([_]bool{ false, true }) |sandboxed| {
        const vm = if (sandboxed)
            try Vm.createSandboxed(testing.allocator, io, 1024 * 1024, 1000)
        else
            try Vm.create(testing.allocator, io, 1024 * 1024);
        defer vm.destroy();
        try vm.protect(Vm, installTable, vm);
        try expectRun(vm, source);
    }
}

fn expectRun(vm: *Vm, source: []const u8) !void {
    vm.run(source, "=test") catch {
        try testing.expectEqualStrings("", vm.takeError());
    };
}

/// Sets the global `name` to an image decoded from Base64.
const SetImage = struct {
    name: [:0]const u8,
    data: []const u8 = png_base64,
    pushed: bool = false,

    fn body(vm: *Vm, self: *SetImage) void {
        self.pushed = Media.pushBase64(vm.state, self.data);
        if (self.pushed) c.lua_setglobal(vm.state, self.name);
    }

    fn run(vm: *Vm, name: [:0]const u8) lua.Error!void {
        var self: SetImage = .{ .name = name };
        try vm.protect(SetImage, body, &self);
        std.debug.assert(self.pushed);
    }
};

fn collect(vm: *Vm) void {
    _ = c.lua_gc(vm.state, c.LUA_GCCOLLECT);
}

test "an image infers its type from its bytes and is read-only" {
    try runInBoth(testing.io,
        \\for mime, bytes in pairs({
        \\  ["image/png"] = png, ["image/jpeg"] = "\xff\xd8\xff\xe0", ["image/gif"] = "GIF89a",
        \\  ["image/webp"] = "RIFF\0\0\0\0WEBP",
        \\}) do
        \\  local image = content.image(bytes)
        \\  assert(type(image) == "userdata" and image.kind == "image" and image.mime == mime)
        \\  assert(image.size == #bytes and image:bytes() == bytes and image.other == nil)
        \\  assert(tostring(image) == "[" .. mime .. ", " .. #bytes .. " bytes]")
        \\  for _, key in ipairs({ "kind", "mime", "size", "other" }) do
        \\    local ok, err = pcall(function() image[key] = 1 end)
        \\    assert(not ok and err:find("jig.Media is read-only", 1, true), err)
        \\  end
        \\  assert(getmetatable(image) == false)
        \\end
        \\for _, bytes in ipairs({ "", "text", "<svg/>", "\x89PNG", "RIFF\0\0\0\0WAVE" }) do
        \\  local ok, err = pcall(content.image, bytes)
        \\  assert(not ok and err:find("not a PNG, JPEG, GIF, or WebP image", 1, true), err)
        \\end
        \\for _, value in ipairs({ 1, true, {}, content.image(png), json.null }) do
        \\  assert(not pcall(content.image, value))
        \\end
        \\assert(not pcall(content.image))
        \\assert(not pcall(content.image(png).bytes, "text"))
        \\local ok, err = pcall(json.encode, { content.image(png) })
        \\assert(not ok and err:find("jig.Media has no JSON form", 1, true), err)
    );
}

test "an image returns one string without copying its bytes" {
    const vm = try Vm.create(testing.allocator, testing.io, 1024 * 1024);
    defer vm.destroy();
    const room = vm.binary_room;
    try SetImage.run(vm, "image");
    try testing.expectEqual(room - png_cost, vm.binary_room);

    try expectRun(vm, "first = image:bytes() second = image:bytes()");
    try testing.expectEqual(room - png_cost, vm.binary_room);
    _ = c.lua_getglobal(vm.state, "first");
    _ = c.lua_getglobal(vm.state, "second");
    _ = c.lua_getglobal(vm.state, "image");
    const first = lua.string(vm.state, -3).?;
    try testing.expectEqualSlices(u8, png, first);
    try testing.expectEqual(0, first.ptr[first.len]);
    try testing.expectEqual(first.ptr, lua.string(vm.state, -2).?.ptr);
    try testing.expectEqual(first.ptr, Media.at(vm.state, -1).?.bytes.ptr);
    c.lua_settop(vm.state, 0);
}

test "decoded bytes stay until both the image and its string are collected" {
    for ([_][2][]const u8{ .{ "image", "bytes" }, .{ "bytes", "image" } }) |order| {
        const vm = try Vm.create(testing.allocator, testing.io, 1024 * 1024);
        defer vm.destroy();
        const room = vm.binary_room;
        try SetImage.run(vm, "image");
        try expectRun(vm, "bytes = image:bytes()");
        var buffer: [32]u8 = undefined;
        try expectRun(vm, try std.mem.print(&buffer, "{s} = nil", .{order[0]}));
        collect(vm);
        try testing.expectEqual(room - png_cost, vm.binary_room);
        try expectRun(vm, "assert((bytes or image:bytes()) == '\\137PNG\\r\\n\\26\\n\\0\\255')");
        try expectRun(vm, try std.mem.print(&buffer, "{s} = nil", .{order[1]}));
        collect(vm);
        try testing.expectEqual(room, vm.binary_room);
    }
}

test "images that are dropped make room for more in the binary budget" {
    const vm = try Vm.create(testing.allocator, testing.io, 1024 * 1024);
    defer vm.destroy();
    vm.binary_room = 2 * png_cost;
    for (0..5) |_| try SetImage.run(vm, "image");
    try SetImage.run(vm, "other");
    try testing.expectError(error.Lua, SetImage.run(vm, "third"));
    try testing.expect(std.mem.find(u8, vm.takeError(), "too much binary data is in use") != null);
    try expectRun(vm, "image, other = nil, nil");
    collect(vm);
    try testing.expectEqual(2 * png_cost, vm.binary_room);
}

test "data that is not a supported image pushes nothing and keeps the binary budget" {
    const vm = try Vm.create(testing.allocator, testing.io, 1024 * 1024);
    defer vm.destroy();
    const room = vm.binary_room;
    for ([_][]const u8{ "", "a", "****", "aGVsbG8=" }) |data| {
        var set: SetImage = .{ .name = "image", .data = data };
        try vm.protect(SetImage, SetImage.body, &set);
        try testing.expect(!set.pushed);
    }
    collect(vm);
    try testing.expectEqual(room, vm.binary_room);
}

test "a failed allocation while an image is pushed leaks nothing and keeps the binary budget" {
    var failures: usize = 0;
    while (true) : (failures += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        const vm = try Vm.create(failing.allocator(), testing.io, 1024 * 1024);
        defer vm.destroy();
        const room = vm.binary_room;
        failing.fail_index = failing.alloc_index + failures;
        const result = SetImage.run(vm, "image");
        failing.fail_index = std.math.maxInt(usize);
        if (result) |_| break else |_| c.lua_settop(vm.state, 0);
        collect(vm);
        try testing.expectEqual(room, vm.binary_room);
        try SetImage.run(vm, "image");
    }
    try testing.expect(failures > 2);
}

const ReadBody = struct {
    arena: Allocator,
    body: content.Body = &.{},

    fn run(vm: *Vm, self: *ReadBody) void {
        _ = c.lua_getglobal(vm.state, "value");
        self.body = lua.read(vm.state, parts.Body, self.arena, -1, .{ .call = "test" }).parts;
    }
};

test "a bundle accepts an image under its own MIME type" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const vm = try Vm.create(testing.allocator, testing.io, 1024 * 1024);
    defer vm.destroy();
    try vm.protect(Vm, installTable, vm);
    var read: ReadBody = .{ .arena = arena.allocator() };

    try expectRun(vm, "image = content.image(png) value = { { bundle = { [image.mime] = image } } }");
    try vm.protect(ReadBody, ReadBody.run, &read);
    try testing.expectEqualStrings(png_base64, read.body[0].bundle.get("image/png").?.text);

    for ([_][]const u8{ "image/jpeg", "text/plain", content.mime_segments }) |mime| {
        var buffer: [128]u8 = undefined;
        try expectRun(vm, try std.mem.print(&buffer, "value = {{ {{ bundle = {{ [\"{s}\"] = image }} }} }}", .{mime}));
        try testing.expectError(error.Lua, vm.protect(ReadBody, ReadBody.run, &read));
        try testing.expect(std.mem.find(u8, vm.takeError(), "has an image of type image/png") != null);
    }
}

test "the images in one value can hold as many bytes as the VM" {
    var counting: CountingAllocator = .init(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(counting.allocator());
    defer arena.deinit();
    const vm = try Vm.create(testing.allocator, testing.io, 1024 * 1024);
    defer vm.destroy();
    try vm.protect(Vm, installTable, vm);
    var read: ReadBody = .{ .arena = arena.allocator() };
    try expectRun(vm,
        \\local image = content.image(png .. ("a"):rep(200 * 1024))
        \\function parts(count)
        \\  local list = {}
        \\  for i = 1, count do list[i] = { bundle = { [image.mime] = image } } end
        \\  return list
        \\end
        \\value = parts(4)
    );
    try vm.protect(ReadBody, ReadBody.run, &read);
    try testing.expectEqual(4, read.body.len);

    _ = arena.reset(.free_all);
    counting.reset();
    try expectRun(vm, "value = parts(64)");
    try testing.expectError(error.Lua, vm.protect(ReadBody, ReadBody.run, &read));
    try testing.expectStringStartsWith(vm.takeError(), "the images hold more than 1048576 bytes");
    try testing.expect(counting.counts().peak < 4 * 1024 * 1024);
}
