//! Temporary macOS NSPasteboard clipboard image backend.
//!
//! TEMPORARY: Blocked on Kitty clipboard protocol (OSC 5522 / mode 5522)
//! support in libvaxis (tracked in squawkbox jig-ui/T-134). Remove or demote
//! once vaxis handles mode 5522 paste events natively over the terminal.

const std = @import("std");
const ui_content = @import("../../protocol/content.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const Id = ?*anyopaque;
const Class = ?*anyopaque;
const Sel = ?*anyopaque;

const ObjcGetClass = *const fn ([*:0]const u8) callconv(.c) Class;
const SelRegisterName = *const fn ([*:0]const u8) callconv(.c) Sel;
const AutoreleasePush = *const fn () callconv(.c) ?*anyopaque;
const AutoreleasePop = *const fn (?*anyopaque) callconv(.c) void;

const MsgSend0 = *const fn (Id, Sel) callconv(.c) Id;
const MsgSend1Ptr = *const fn (Id, Sel, Id) callconv(.c) Id;
const MsgSend1CStr = *const fn (Id, Sel, [*:0]const u8) callconv(.c) Id;
const MsgSendUsize = *const fn (Id, Sel) callconv(.c) usize;
const MsgSendBytes = *const fn (Id, Sel) callconv(.c) ?[*]const u8;
const MsgSendRepr = *const fn (Id, Sel, usize, Id) callconv(.c) Id;

/// NSBitmapImageFileTypePNG from AppKit/NSBitmapImageRep.h.
const ns_bitmap_image_file_type_png: usize = 4;

const Api = struct {
    get_class: ObjcGetClass,
    register_sel: SelRegisterName,
    pool_push: AutoreleasePush,
    pool_pop: AutoreleasePop,
    msg0: MsgSend0,
    msg1_ptr: MsgSend1Ptr,
    msg1_cstr: MsgSend1CStr,
    msg_usize: MsgSendUsize,
    msg_bytes: MsgSendBytes,
    msg_repr: MsgSendRepr,
};

var api_lock: Io.Mutex = .init;
var api_loaded: bool = false;
var api_state: ?Api = null;

fn loadApi(io: Io) ?Api {
    api_lock.lockUncancelable(io);
    defer api_lock.unlock(io);
    if (api_loaded) return api_state;
    api_loaded = true;

    // AppKit registers Objective-C classes globally and must stay loaded.
    var objc_lib = std.DynLib.open("/usr/lib/libobjc.A.dylib") catch return null;
    _ = std.DynLib.open("/System/Library/Frameworks/AppKit.framework/AppKit") catch return null;

    const get_class = objc_lib.lookup(ObjcGetClass, "objc_getClass") orelse return null;
    const register_sel = objc_lib.lookup(SelRegisterName, "sel_registerName") orelse return null;
    const pool_push = objc_lib.lookup(AutoreleasePush, "objc_autoreleasePoolPush") orelse return null;
    const pool_pop = objc_lib.lookup(AutoreleasePop, "objc_autoreleasePoolPop") orelse return null;
    const raw_send = objc_lib.lookup(*const anyopaque, "objc_msgSend") orelse return null;

    api_state = .{
        .get_class = get_class,
        .register_sel = register_sel,
        .pool_push = pool_push,
        .pool_pop = pool_pop,
        .msg0 = @ptrCast(@alignCast(raw_send)),
        .msg1_ptr = @ptrCast(@alignCast(raw_send)),
        .msg1_cstr = @ptrCast(@alignCast(raw_send)),
        .msg_usize = @ptrCast(@alignCast(raw_send)),
        .msg_bytes = @ptrCast(@alignCast(raw_send)),
        .msg_repr = @ptrCast(@alignCast(raw_send)),
    };
    return api_state;
}

/// Reads an image from macOS `NSPasteboard.generalPasteboard` as raw encoded
/// bytes (PNG, JPEG, GIF, WebP, or TIFF converted to PNG), or null when none
/// fits within `ui_content.max_image_bytes`.
pub fn readImageBytes(
    gpa: Allocator,
    io: Io,
    _: ?*const std.process.Environ.Map,
) Allocator.Error!?[]u8 {
    const api = loadApi(io) orelse return null;
    const pool = api.pool_push();
    defer api.pool_pop(pool);

    const pb_cls = api.get_class("NSPasteboard") orelse return null;
    const str_cls = api.get_class("NSString") orelse return null;
    const sel_general = api.register_sel("generalPasteboard") orelse return null;
    const sel_utf8 = api.register_sel("stringWithUTF8String:") orelse return null;
    const sel_data_for_type = api.register_sel("dataForType:") orelse return null;
    const sel_length = api.register_sel("length") orelse return null;
    const sel_bytes = api.register_sel("bytes") orelse return null;

    const pb = api.msg0(pb_cls, sel_general) orelse return null;

    const direct_utis = [_][*:0]const u8{
        "public.png",
        "public.jpeg",
        "com.compuserve.gif",
        "org.webmproject.webp",
    };
    for (direct_utis) |uti| {
        const ns_uti = api.msg1_cstr(str_cls, sel_utf8, uti) orelse continue;
        const data = api.msg1_ptr(pb, sel_data_for_type, ns_uti) orelse continue;
        return copyNsData(gpa, api, data, sel_length, sel_bytes);
    }

    // Screenshots and some apps put TIFF on the pasteboard; convert to PNG.
    const tiff_uti = api.msg1_cstr(str_cls, sel_utf8, "public.tiff") orelse return null;
    const tiff_data = api.msg1_ptr(pb, sel_data_for_type, tiff_uti) orelse return null;
    const rep_cls = api.get_class("NSBitmapImageRep") orelse return null;
    const dict_cls = api.get_class("NSDictionary") orelse return null;
    const sel_rep = api.register_sel("imageRepWithData:") orelse return null;
    const sel_dict = api.register_sel("dictionary") orelse return null;
    const sel_repr = api.register_sel("representationUsingType:properties:") orelse return null;

    const rep = api.msg1_ptr(rep_cls, sel_rep, tiff_data) orelse return null;
    const props = api.msg0(dict_cls, sel_dict) orelse return null;
    const png_data = api.msg_repr(rep, sel_repr, ns_bitmap_image_file_type_png, props) orelse return null;
    return copyNsData(gpa, api, png_data, sel_length, sel_bytes);
}

fn copyNsData(
    gpa: Allocator,
    api: Api,
    data: Id,
    sel_length: Sel,
    sel_bytes: Sel,
) Allocator.Error!?[]u8 {
    const len = api.msg_usize(data, sel_length);
    if (len == 0 or len > ui_content.max_image_bytes) return null;
    const ptr = api.msg_bytes(data, sel_bytes) orelse return null;
    return try gpa.dupe(u8, ptr[0..len]);
}

const testing = std.testing;

test "macOS NSPasteboard backend loads and queries without leaking" {
    const bytes = try readImageBytes(testing.allocator, testing.io, null);
    if (bytes) |buf| testing.allocator.free(buf);
}
