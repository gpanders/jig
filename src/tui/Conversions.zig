//! Converted forms of the code blocks that the TUI shows. A block that is drawn
//! waits here until the TUI requests its form from the core.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");

const actions = @import("../protocol/actions.zig");
const Role = @import("../protocol/content.zig").Role;
const protocol = @import("../protocol/protocol.zig");
const images = @import("images.zig");

const Conversions = @This();

/// The number of requests that can be open at once.
pub const max_open = 4;
const max_entries = 64;
const max_waiting = 256;
const max_bytes: usize = 32 * 1024 * 1024;

gpa: Allocator,
store: images.Images = .{},
entries: std.ArrayList(*Entry) = .empty,
/// The languages with converters. Owned.
languages: []const []const u8 = &.{},
/// The colors to request. No request is sent while they are null.
colors: ?Colors = null,
/// While set, drawing a block does not request its form.
paused: bool = false,
clock: u64 = 0,
/// Changes when a drawn block can have a new form.
generation: u32 = 0,
/// Images that the terminal can still hold and no block shows.
retired: std.ArrayList(u32) = .empty,

/// The `options` of a `convert` request.
pub const Colors = struct {
    theme_mode: enum { dark, light },
    roles: std.EnumArray(Role, ?[3]u8) = .initFill(null),

    /// Leaves out the roles without a color.
    pub fn jsonStringify(self: Colors, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        try json.objectField("theme_mode");
        try json.write(self.theme_mode);
        try json.objectField("roles");
        try json.beginObject();
        for (std.enums.values(Role)) |role| {
            const rgb = self.roles.get(role) orelse continue;
            try json.objectField(role.name());
            try json.print("\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ rgb[0], rgb[1], rgb[2] });
        }
        try json.endObject();
        try json.endObject();
    }
};

/// A form of a code block that the TUI can draw.
pub const Form = union(enum) {
    picture: images.Picture,
    text: actions.ConvertResult,
};

pub const Entry = struct {
    language: []const u8,
    text: []const u8,
    form: ?Form = null,
    state: State = .idle,
    stamp: u64 = 0,

    const State = union(enum) {
        idle,
        waiting,
        open: Open,
        done,
    };

    const Open = struct {
        id: u32,
        /// Whether `renew` made the result outdated, and whether the block was
        /// drawn since.
        renewed: enum { no, yes, drawn } = .no,
    };

    fn bytes(self: *const Entry, store: *const images.Images) usize {
        return self.text.len + if (self.form) |form| switch (form) {
            .picture => |picture| if (store.get(picture.id)) |data| data.len else 0,
            .text => |text| text.data.len,
        } else 0;
    }
};

pub fn init(gpa: Allocator) Conversions {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Conversions) void {
    for (self.entries.items) |entry| {
        self.dropForm(entry);
        self.free(entry);
    }
    self.entries.deinit(self.gpa);
    for (self.retired.items) |id| self.store.ids.release(id);
    self.retired.deinit(self.gpa);
    self.store.deinit(self.gpa);
    self.freeLanguages();
    self.* = undefined;
}

/// Stops using the terminal.
pub fn detach(self: *Conversions) void {
    self.store.ids.vx = null;
}

/// Whether a converter for `language` exists.
pub fn lists(self: *const Conversions, language: []const u8) bool {
    for (self.languages) |listed| if (std.ascii.eqlIgnoreCase(listed, language)) return true;
    return false;
}

/// Reads the languages from an agent's action list. Returns whether they
/// changed.
pub fn useActions(self: *Conversions, available: []const protocol.Available) Allocator.Error!bool {
    const options = languageOptions(available);
    const same = options.len == self.languages.len and for (options, self.languages) |option, language| {
        if (!std.mem.eql(u8, option.label, language)) break false;
    } else true;
    if (same) return false;

    const copies = try self.gpa.alloc([]const u8, options.len);
    var made: usize = 0;
    errdefer {
        for (copies[0..made]) |language| self.gpa.free(language);
        self.gpa.free(copies);
    }
    for (options, copies) |option, *language| {
        language.* = try self.gpa.dupe(u8, option.label);
        made += 1;
    }
    self.freeLanguages();
    self.languages = copies;
    self.generation +%= 1;
    self.renew();
    return true;
}

fn languageOptions(available: []const protocol.Available) []const actions.ParamOption {
    for (available) |action| {
        if (!std.mem.eql(u8, action.name, actions.convert.name)) continue;
        for (action.params) |param| if (std.mem.eql(u8, param.name, "lang")) return param.options;
    }
    return &.{};
}

fn freeLanguages(self: *Conversions) void {
    for (self.languages) |language| self.gpa.free(language);
    self.gpa.free(self.languages);
    self.languages = &.{};
}

/// Sets the colors to request. Returns whether they changed.
pub fn setColors(self: *Conversions, colors: Colors) bool {
    if (std.meta.eql(self.colors, colors)) return false;
    self.colors = colors;
    self.renew();
    return true;
}

/// Requests the form of each block again when the block is next drawn. The
/// block keeps its current form until then. Results of open requests are
/// discarded.
pub fn renew(self: *Conversions) void {
    for (self.entries.items) |entry| switch (entry.state) {
        .open => |*open| open.renewed = .yes,
        else => entry.state = .idle,
    };
}

/// Like `renew`, after the connection of the open requests closed.
pub fn disconnected(self: *Conversions) void {
    for (self.entries.items) |entry| entry.state = .idle;
}

/// The current form of a block.
pub fn find(self: *const Conversions, language: []const u8, text: []const u8) ?Form {
    const entry = self.entryOf(language, text) orelse return null;
    return entry.form;
}

/// The current form of a block that is being drawn. Requests a form if needed.
pub fn draw(self: *Conversions, language: []const u8, text: []const u8) Allocator.Error!?Form {
    if (self.paused) return self.find(language, text);
    self.clock += 1;
    const entry = self.entryOf(language, text) orelse add: {
        if (self.entries.items.len >= max_waiting and !self.dropOldest(.without_form)) return null;
        const entry = try self.gpa.create(Entry);
        errdefer self.gpa.destroy(entry);
        const owned_language = try self.gpa.dupe(u8, language);
        errdefer self.gpa.free(owned_language);
        const owned_text = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(owned_text);
        entry.* = .{ .language = owned_language, .text = owned_text };
        try self.entries.append(self.gpa, entry);
        break :add entry;
    };
    entry.stamp = self.clock;
    switch (entry.state) {
        .idle => entry.state = .waiting,
        .open => |*open| if (open.renewed == .yes) {
            open.renewed = .drawn;
        },
        .waiting, .done => {},
    }
    return entry.form;
}

/// The block to request next, or null when none waits, no more requests can be
/// open, or the colors are unknown. The caller sets its state to `open`.
pub fn next(self: *Conversions) ?*Entry {
    if (self.colors == null) return null;
    var open: usize = 0;
    var latest: ?*Entry = null;
    for (self.entries.items) |entry| switch (entry.state) {
        .open => open += 1,
        .waiting => {
            const newer = if (latest) |found| entry.stamp > found.stamp else true;
            if (newer) latest = entry;
        },
        .idle, .done => {},
    };
    return if (open < max_open) latest else null;
}

/// Ends request `id`. `result` is its JSON result, or null when it failed.
/// Returns whether a block has a new form, or null if `id` is not an open
/// request.
pub fn settle(self: *Conversions, id: u32, result: ?[]const u8) Allocator.Error!?bool {
    const entry = for (self.entries.items) |entry| {
        if (entry.state == .open and entry.state.open.id == id) break entry;
    } else return null;
    const renewed = entry.state.open.renewed;
    entry.state = switch (renewed) {
        .no => .done,
        .yes => .idle,
        .drawn => .waiting,
    };
    if (renewed != .no) return false;
    const json = result orelse return false;
    const form = try self.read(json);
    if (form == null and entry.form == null) return false;
    errdefer comptime unreachable;
    self.dropForm(entry);
    entry.form = form;
    self.generation +%= 1;
    self.trim();
    return true;
}

fn read(self: *Conversions, json: []const u8) Allocator.Error!?Form {
    if (json.len == 0) return null;
    const parsed = std.json.parseFromSlice(?actions.ConvertResult, self.gpa, json, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const result = parsed.value orelse return null;
    if (std.mem.eql(u8, result.mime, images.mime_png)) {
        try self.retired.ensureTotalCapacity(self.gpa, self.retired.items.len + self.store.count() + 1);
        const picture = try self.store.add(self.gpa, result.data) orelse return null;
        return .{ .picture = picture };
    }
    if (!std.mem.startsWith(u8, result.mime, "text/")) return null;
    const mime = try self.gpa.dupe(u8, result.mime);
    errdefer self.gpa.free(mime);
    return .{ .text = .{ .mime = mime, .data = try self.gpa.dupe(u8, result.data) } };
}

/// Drops the oldest blocks over the limits.
fn trim(self: *Conversions) void {
    while (true) {
        var bytes: usize = 0;
        for (self.entries.items) |entry| bytes += entry.bytes(&self.store);
        if (self.entries.items.len <= max_entries and bytes <= max_bytes) return;
        if (!self.dropOldest(.any)) return;
    }
}

fn dropOldest(self: *Conversions, which: enum { any, without_form }) bool {
    var oldest: ?usize = null;
    var stamp: u64 = std.math.maxInt(u64);
    for (self.entries.items, 0..) |entry, index| {
        if (entry.state == .open or (which == .without_form and entry.form != null)) continue;
        if (entry.stamp >= stamp) continue;
        oldest = index;
        stamp = entry.stamp;
    }
    const entry = self.entries.swapRemove(oldest orelse return false);
    self.dropForm(entry);
    self.free(entry);
    return true;
}

/// Frees the form of `entry`. The terminal keeps a picture until `send`.
/// `retired` has room for each picture in the store.
fn dropForm(self: *Conversions, entry: *Entry) void {
    const form = entry.form orelse return;
    entry.form = null;
    switch (form) {
        .picture => |picture| if (self.store.remove(self.gpa, picture.id)) {
            self.retired.appendAssumeCapacity(picture.id);
        },
        .text => |text| {
            self.gpa.free(text.mime);
            self.gpa.free(text.data);
        },
    }
}

fn free(self: *Conversions, entry: *Entry) void {
    self.gpa.free(entry.language);
    self.gpa.free(entry.text);
    self.gpa.destroy(entry);
}

fn entryOf(self: *const Conversions, language: []const u8, text: []const u8) ?*Entry {
    for (self.entries.items) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.language, language) and std.mem.eql(u8, entry.text, text)) return entry;
    }
    return null;
}

/// Sends the pictures listed in `missing` to the terminal and deletes those
/// that no block shows. A render must follow. Returns whether a picture was
/// deferred.
pub fn send(
    self: *Conversions,
    vx: *vaxis.Vaxis,
    writer: *std.Io.Writer,
    missing: []const u32,
    options: images.SendOptions,
) (Allocator.Error || std.Io.Writer.Error)!bool {
    while (self.retired.items.len > 0) {
        const id = self.retired.items[self.retired.items.len - 1];
        if (vx.hasImage(id)) try images.freeImage(vx, writer, id, .next_render);
        self.store.ids.release(id);
        self.retired.items.len -= 1;
    }
    return images.send(&self.store, self.gpa, vx, writer, missing, options);
}

/// Deletes the pictures from the terminal.
pub fn deleteAll(self: *Conversions, vx: *vaxis.Vaxis, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    for (self.retired.items) |id| if (vx.hasImage(id)) try images.freeImage(vx, writer, id, .now);
    try images.deleteAll(&self.store, vx, writer);
}

const testing = std.testing;

fn testConversions() !Conversions {
    var self: Conversions = .init(testing.allocator);
    errdefer self.deinit();
    try testing.expect(try self.useActions(&.{.{
        .name = "convert",
        .label = "",
        .params = &.{.{ .name = "lang", .options = &.{.{ .label = "dot" }} }},
    }}));
    _ = self.setColors(.{ .theme_mode = .dark });
    return self;
}

test "drawn blocks are requested latest first, with a limit on open requests" {
    var self = try testConversions();
    defer self.deinit();
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f" }) |text| {
        try testing.expectEqual(null, try self.draw("dot", text));
    }
    for ([_][]const u8{ "f", "e", "d", "c" }, 1..) |text, id| {
        const entry = self.next().?;
        try testing.expectEqualStrings(text, entry.text);
        entry.state = .{ .open = .{ .id = @intCast(id) } };
    }
    try testing.expectEqual(null, self.next());
    try testing.expectEqual(false, try self.settle(2, null));
    try testing.expectEqualStrings("b", self.next().?.text);
    try testing.expectEqual(null, try self.settle(2, ""));
}

test "a block keeps its form until a request for new colors ends" {
    var self = try testConversions();
    defer self.deinit();
    _ = try self.draw("dot", "a");
    self.next().?.state = .{ .open = .{ .id = 1 } };
    try testing.expectEqual(true, try self.settle(1, "{\"mime\":\"text/plain\",\"data\":\"dark\"}"));
    try testing.expectEqual(null, self.next());

    try testing.expect(self.setColors(.{ .theme_mode = .light }));
    try testing.expectEqual(null, self.next());
    try testing.expectEqualStrings("dark", (try self.draw("DOT", "a")).?.text.data);
    self.next().?.state = .{ .open = .{ .id = 2 } };
    try testing.expectEqual(true, try self.settle(2, "{\"mime\":\"text/plain\",\"data\":\"light\"}"));
    try testing.expectEqualStrings("light", self.find("dot", "a").?.text.data);

    self.renew();
    _ = try self.draw("dot", "a");
    self.next().?.state = .{ .open = .{ .id = 3 } };
    try testing.expectEqual(true, try self.settle(3, "null"));
    try testing.expectEqual(null, self.find("dot", "a"));
}

test "a request that is open during a renewal still counts, and its result is discarded" {
    var self = try testConversions();
    defer self.deinit();
    for ([_][]const u8{ "a", "b", "c", "d" }, 1..) |text, id| {
        _ = try self.draw("dot", text);
        self.next().?.state = .{ .open = .{ .id = @intCast(id) } };
    }
    try testing.expect(self.setColors(.{ .theme_mode = .light }));
    _ = try self.draw("dot", "a");
    try testing.expectEqual(null, self.next());
    const result = "{\"mime\":\"text/plain\",\"data\":\"dark\"}";
    try testing.expectEqual(false, try self.settle(2, result));
    try testing.expectEqual(null, self.next());
    try testing.expectEqual(false, try self.settle(1, result));
    try testing.expectEqual(null, self.find("dot", "a"));
    try testing.expectEqualStrings("a", self.next().?.text);

    self.disconnected();
    _ = try self.draw("dot", "c");
    try testing.expectEqualStrings("c", self.next().?.text);
}

test "converted forms have a limited count, and a dropped picture leaves the terminal" {
    var term: images.TestTerminal = undefined;
    try term.init(testing.io);
    defer term.deinit();
    var self = try testConversions();
    defer self.deinit();
    self.store.ids.vx = &term.vx;
    defer self.detach();

    _ = try self.draw("dot", "first");
    self.next().?.state = .{ .open = .{ .id = 1 } };
    const png = "{\"mime\":\"image/png\",\"data\":\"" ++ images.test_png ++ "\"}";
    try testing.expectEqual(true, try self.settle(1, png));
    const picture = self.find("dot", "first").?.picture;
    _ = try self.send(&term.vx, &term.discard.writer, try term.show(&.{picture.id}), .{});
    try testing.expect(term.vx.hasImage(picture.id));

    var buffer: [16]u8 = undefined;
    for (2..max_entries + 2) |id| {
        _ = try self.draw("dot", try std.mem.print(&buffer, "{d}", .{id}));
        self.next().?.state = .{ .open = .{ .id = @intCast(id) } };
        _ = try self.settle(@intCast(id), "{\"mime\":\"text/plain\",\"data\":\"x\"}");
    }
    try testing.expectEqual(max_entries, self.entries.items.len);
    try testing.expectEqual(null, self.find("dot", "first"));
    _ = try self.send(&term.vx, &term.discard.writer, &.{}, .{});
    try testing.expect(!term.vx.hasImage(picture.id));
}

test "a result that the TUI cannot draw leaves the block as code" {
    var self = try testConversions();
    defer self.deinit();
    for ([_][]const u8{
        "{\"mime\":\"image/png\",\"data\":\"bm90IGEgUE5H\"}",
        "{\"mime\":\"application/json\",\"data\":\"{}\"}",
        "[",
    }, 1..) |json, id| {
        self.renew();
        _ = try self.draw("dot", "a");
        self.next().?.state = .{ .open = .{ .id = @intCast(id) } };
        try testing.expectEqual(false, try self.settle(@intCast(id), json));
    }
}
