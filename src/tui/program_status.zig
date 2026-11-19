//! Reports what jig is doing to the terminal, with the program status
//! protocol (OSC 7501). A terminal that does not know it ignores it.

const std = @import("std");

pub const State = enum { idle, working, done, blocked, @"error" };

/// What a blocked program waits for.
pub const Kind = enum { permission, question, auth };

pub const Report = struct {
    state: State,
    kind: ?Kind = null,
    /// One line for a person. Control characters become spaces.
    msg: []const u8 = "",

    pub fn eql(a: Report, b: Report) bool {
        return a.state == b.state and a.kind == b.kind and std.mem.eql(u8, a.msg, b.msg);
    }
};

const app = "jig";
/// The longest `msg` the protocol allows, before encoding.
const max_msg = 2048;

/// Writes `report`, which replaces the one before it.
pub fn write(writer: *std.Io.Writer, report: Report) std.Io.Writer.Error!void {
    try writer.print("\x1b]7501;state={t}:app=" ++ app, .{report.state});
    if (report.kind) |kind| try writer.print(":kind={t}", .{kind});
    if (report.msg.len > 0) {
        var line: [max_msg]u8 = undefined;
        const text = clean(&line, report.msg);
        var encoded: [std.base64.standard.Encoder.calcSize(max_msg)]u8 = undefined;
        try writer.print(":msg={s}", .{std.base64.standard.Encoder.encode(&encoded, text)});
    }
    try writer.writeAll("\x1b\\");
}

/// Removes the report, for when jig stops.
pub fn clear(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("\x1b]7501;state=clear\x1b\\");
}

/// `text` with each control character as a space, cut to fit `out` at the
/// start of a character.
fn clean(out: []u8, text: []const u8) []const u8 {
    var end = @min(text.len, out.len);
    if (end < text.len) {
        while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    }
    var view = std.unicode.Utf8View.initUnchecked(text[0..end]);
    var iterator = view.iterator();
    var len: usize = 0;
    while (iterator.nextCodepointSlice()) |slice| {
        const codepoint = std.unicode.utf8Decode(slice) catch 0xfffd;
        const control = codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f);
        if (control) {
            out[len] = ' ';
            len += 1;
        } else {
            @memcpy(out[len..][0..slice.len], slice);
            len += slice.len;
        }
    }
    return out[0..len];
}

const testing = std.testing;

fn written(report: Report) ![]const u8 {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write(&writer, report);
    return testing.allocator.dupe(u8, writer.buffered());
}

test "a report names the state and the app" {
    const out = try written(.{ .state = .working });
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("\x1b]7501;state=working:app=jig\x1b\\", out);
}

test "a blocked report says what it waits for, and its message is base64 on one line" {
    const out = try written(.{ .state = .blocked, .kind = .permission, .msg = "Allow\nbash?" });
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("\x1b]7501;state=blocked:app=jig:kind=permission:msg=QWxsb3cgYmFzaD8=\x1b\\", out);
}

test "an error report has the error as its message" {
    const out = try written(.{ .state = .@"error", .msg = "rate limited" });
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("\x1b]7501;state=error:app=jig:msg=cmF0ZSBsaW1pdGVk\x1b\\", out);
}

test "a long message is cut at the start of a character" {
    const long: [1500][2]u8 = @splat("\u{e9}".*);
    var line: [max_msg]u8 = undefined;
    const text = clean(&line, std.mem.sliceAsBytes(&long));
    try testing.expectEqual(@as(usize, max_msg), text.len);
    try testing.expect(std.unicode.utf8ValidateSlice(text));
}

test "clear removes the report" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try clear(&writer);
    try testing.expectEqualStrings("\x1b]7501;state=clear\x1b\\", writer.buffered());
}
