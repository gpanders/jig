//! Prompt attachment descriptors, captured payloads, occurrence metadata,
//! and UTF-8 byte-range validation and rebasing helpers.

const std = @import("std");
const Allocator = std.mem.Allocator;

const owned = @import("../base/owned.zig");
const content = @import("content.zig");
const results = @import("result.zig");

/// Maximum attachment occurrences accepted on a single prompt.
pub const max_prompt_occurrences: usize = 64;

/// Maximum completion candidates returned by one `complete` action call.
pub const max_complete_items: usize = 1000;

/// Maximum serialized JSON byte size accepted for one `complete` action result.
pub const max_complete_bytes: usize = 1024 * 1024;

/// Maximum literal separator strings accepted in one `complete` action result.
pub const max_separators: usize = 32;

/// Maximum UTF-8 byte length accepted for one extension text attachment.
pub const max_extension_text_bytes: usize = 256 * 1024;

/// Maximum aggregate UTF-8 byte length accepted for resolved reference text on one prompt.
pub const max_prompt_text_bytes: usize = 1024 * 1024;

/// Maximum serialized JSON byte length accepted for one resolved reference's UI presentation.
pub const max_presentation_bytes: usize = 256 * 1024;

/// Metadata describing a registered attachment provider advertised to UIs.
pub const AttachmentProvider = struct {
    /// Registered provider name.
    name: []const u8,
    /// Non-empty trigger prefix used in prompt editors (for example `@` or `#`).
    prefix: []const u8,
    /// Optional human-readable description shown in completion menus.
    description: []const u8 = "",
    /// Optional UI icon name or raw SVG string.
    icon: ?[]const u8 = null,
    /// Whether the provider exposes a `complete` callback.
    can_complete: bool = false,
    /// Whether the provider exposes a `resolve` callback.
    can_resolve: bool = false,
};

/// Zero-based half-open UTF-8 byte range `[start, end)` into unexpanded prompt text.
pub const ByteRange = struct {
    /// Inclusive starting byte offset.
    start: u32,
    /// Exclusive ending byte offset.
    end: u32,
};

/// Submitted prompt attachment descriptor in `prompt_send` and `prompts_returned`.
pub const PromptAttachment = struct {
    /// Zero-based half-open UTF-8 byte range in the prompt text. Required for
    /// `paste` and `reference`, optional for directly supplied `image`.
    range: ?ByteRange = null,
    /// Attachment payload or unresolved reference descriptor.
    kind: Kind,

    /// Submitted attachment variant.
    pub const Kind = union(enum) {
        /// Base64-encoded image payload.
        image: content.Image,
        /// Captured pasted text substituted at `range`.
        paste: []const u8,
        /// Accepted reference resolved by the core during submission.
        reference: Reference,
    };

    /// Reference identifier supplied by a client for core resolution.
    pub const Reference = struct {
        /// Registered attachment provider name.
        provider: []const u8,
        /// Full provider-defined reference value.
        value: []const u8,
    };

    pub fn dupe(self: PromptAttachment, gpa: Allocator) Allocator.Error!PromptAttachment {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: PromptAttachment, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Links an occurrence in the prompt text to a shared entry in `payloads`.
pub const AttachmentOccurrence = struct {
    /// Zero-based half-open UTF-8 byte range in the unexpanded prompt text.
    /// Null for directly supplied images without an inline marker.
    range: ?ByteRange = null,
    /// Zero-based index into the prompt's `payloads` slice.
    payload: u32,
    /// Original editor value spelling when distinct from the canonical payload value.
    value: ?[]const u8 = null,

    pub fn dupe(self: AttachmentOccurrence, gpa: Allocator) Allocator.Error!AttachmentOccurrence {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: AttachmentOccurrence, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Shared captured attachment payload stored once per prompt.
pub const AttachmentPayload = union(enum) {
    /// Base64-encoded direct image payload.
    image: content.Image,
    /// Captured pasted text.
    paste: []const u8,
    /// Resolved reference content and presentation metadata.
    reference: ResolvedReference,

    pub fn dupe(self: AttachmentPayload, gpa: Allocator) Allocator.Error!AttachmentPayload {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: AttachmentPayload, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Captured content and optional presentation for one resolved reference.
pub const ResolvedReference = struct {
    /// Registered attachment provider name.
    provider: []const u8,
    /// Canonical provider-defined value used for deduplication and re-resolution.
    value: []const u8,
    /// Displayed reference identifier shown in the UI and model envelope.
    display: []const u8,
    /// Captured content supplied to the model and raw inspection view.
    content: results.ResultContent,
    /// Extension data.
    details: results.Result.Details = .{},
    /// Optional reference presentation.
    presentation: ?results.Presentation.Setting = null,
    /// MIME type describing `content`, when declared or detected.
    mime: ?[]const u8 = null,
    /// Optional UI icon name or raw SVG string.
    icon: ?[]const u8 = null,
    /// Optional UI summary shown alongside the reference identifier.
    summary: ?content.Block = null,
    /// Optional custom UI body rendered when expanded.
    body: content.Body = &.{},
    /// File metadata for built-in file references.
    file: ?content.File = null,
    /// True when file contents were omitted and only path metadata was attached.
    path_only: bool = false,

    pub fn hidden(self: ResolvedReference) bool {
        return if (self.presentation) |setting| setting == .hidden else false;
    }

    pub fn shown(self: ResolvedReference) results.Presentation {
        if (self.presentation) |setting| return switch (setting) {
            .hidden => .{},
            .shown => |value| value,
        };
        return .{ .summary = self.summary, .body = if (self.body.len > 0) self.body else null };
    }

    pub fn jsonStringify(self: ResolvedReference, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        inline for (@typeInfo(ResolvedReference).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "details")) {
                if (self.details.json) |details| {
                    try json.objectField(name);
                    try json.write(details);
                }
            } else {
                try json.objectField(name);
                try json.write(@field(self, name));
            }
        }
        try json.endObject();
    }

    pub fn dupe(self: ResolvedReference, gpa: Allocator) Allocator.Error!ResolvedReference {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: ResolvedReference, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Returns whether `range` is a valid non-empty UTF-8 byte range inside `text`.
pub fn validateByteRange(text: []const u8, range: ByteRange) bool {
    if (range.start >= range.end) return false;
    if (range.end > text.len) return false;
    if (!isUtf8Boundary(text, range.start)) return false;
    if (!isUtf8Boundary(text, range.end)) return false;
    return true;
}

fn isUtf8Boundary(text: []const u8, index: usize) bool {
    if (index > text.len) return false;
    if (index == 0 or index == text.len) return true;
    return (text[index] & 0xC0) != 0x80;
}

/// Validates submitted prompt attachments against `text`, returning a static
/// error message on the first invalid item or null when valid.
pub fn validateSubmitted(text: []const u8, items: []const PromptAttachment) ?[]const u8 {
    if (items.len > max_prompt_occurrences) {
        return "too many attachments on one prompt";
    }
    var ranges: [max_prompt_occurrences]ByteRange = undefined;
    var range_count: usize = 0;
    var image_count: usize = 0;
    for (items) |item| {
        if (item.range) |range| {
            if (!validateByteRange(text, range)) {
                return "invalid attachment byte range";
            }
            ranges[range_count] = range;
            range_count += 1;
        } else if (item.kind != .image) {
            return "attachment requires a byte range";
        }
        switch (item.kind) {
            .image => |img| {
                image_count += 1;
                if (image_count > content.max_prompt_images) {
                    return "too many images on one prompt";
                }
                if (validateImage(img)) |reason| return reason;
            },
            .paste => {},
            .reference => |ref| {
                if (ref.provider.len == 0 or ref.value.len == 0) {
                    return "invalid reference attachment";
                }
            },
        }
    }
    sortRanges(ranges[0..range_count]);
    var i: usize = 1;
    while (i < range_count) : (i += 1) {
        if (ranges[i - 1].end > ranges[i].start) {
            return "overlapping attachment byte ranges";
        }
    }
    return null;
}

/// Validates a single image payload for MIME type, base64 encoding, and size.
pub fn validateImage(img: content.Image) ?[]const u8 {
    if (!content.isSupportedImageType(img.media_type)) {
        return "unsupported image media type";
    }
    const decoded = std.base64.standard.Decoder.calcSizeForSlice(img.data) catch {
        return "invalid base64 image data";
    };
    if (decoded > content.max_image_bytes) {
        return "image exceeds maximum size";
    }
    return null;
}

fn sortRanges(ranges: []ByteRange) void {
    var i: usize = 1;
    while (i < ranges.len) : (i += 1) {
        const key = ranges[i];
        var j = i;
        while (j > 0 and rangeLess(key, ranges[j - 1])) : (j -= 1) {
            ranges[j] = ranges[j - 1];
        }
        ranges[j] = key;
    }
}

fn rangeLess(a: ByteRange, b: ByteRange) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.end < b.end;
}

/// Shifts `range` forward by `offset` bytes, saturating on overflow.
pub fn rebaseRange(range: ByteRange, offset: u32) ByteRange {
    return .{
        .start = range.start +| offset,
        .end = range.end +| offset,
    };
}

/// Shifts every positioned attachment in `items` forward by `offset` bytes.
pub fn rebaseSubmitted(items: []PromptAttachment, offset: u32) void {
    if (offset == 0) return;
    for (items) |*item| {
        if (item.range) |range| item.range = rebaseRange(range, offset);
    }
}

/// Shifts every positioned occurrence in `items` forward by `offset` bytes.
pub fn rebaseOccurrences(items: []AttachmentOccurrence, offset: u32) void {
    if (offset == 0) return;
    for (items) |*item| {
        if (item.range) |range| item.range = rebaseRange(range, offset);
    }
}

/// Converts captured `occurrences` and `payloads` back to submitted
/// descriptors for `prompts_returned`.
pub fn toSubmitted(
    gpa: Allocator,
    occurrences: []const AttachmentOccurrence,
    payloads: []const AttachmentPayload,
) Allocator.Error![]const PromptAttachment {
    if (occurrences.len == 0) return &.{};
    var out: std.ArrayList(PromptAttachment) = .empty;
    errdefer {
        for (out.items) |item| item.deinit(gpa);
        out.deinit(gpa);
    }
    try out.ensureTotalCapacity(gpa, occurrences.len);
    for (occurrences) |occ| {
        if (occ.payload >= payloads.len) continue;
        const kind: PromptAttachment.Kind = switch (payloads[occ.payload]) {
            .image => |img| .{ .image = try owned.dupe(gpa, img) },
            .paste => |text| .{ .paste = try gpa.dupe(u8, text) },
            .reference => |ref| .{ .reference = .{
                .provider = try gpa.dupe(u8, ref.provider),
                .value = try gpa.dupe(u8, occ.value orelse ref.value),
            } },
        };
        out.appendAssumeCapacity(.{ .range = occ.range, .kind = kind });
    }
    return out.toOwnedSlice(gpa);
}

/// Validates that `occurrences` reference valid indices inside `payloads` and
/// valid non-overlapping ranges inside `text`.
pub fn validateCaptured(
    text: []const u8,
    occurrences: []const AttachmentOccurrence,
    payloads: []const AttachmentPayload,
) ?[]const u8 {
    if (occurrences.len > max_prompt_occurrences) {
        return "too many attachments on one prompt";
    }
    var ranges: [max_prompt_occurrences]ByteRange = undefined;
    var range_count: usize = 0;
    for (occurrences) |occ| {
        if (occ.payload >= payloads.len) {
            return "attachment occurrence index out of range";
        }
        if (occ.range) |range| {
            if (!validateByteRange(text, range)) {
                return "invalid attachment byte range";
            }
            ranges[range_count] = range;
            range_count += 1;
        } else if (payloads[occ.payload] != .image) {
            return "attachment requires a byte range";
        }
    }
    sortRanges(ranges[0..range_count]);
    var i: usize = 1;
    while (i < range_count) : (i += 1) {
        if (ranges[i - 1].end > ranges[i].start) {
            return "overlapping attachment byte ranges";
        }
    }
    return null;
}

/// Duplicates `payloads` into `gpa`, negotiating each reference's UI `body`
/// against `accept`.
pub fn negotiatePayloads(
    gpa: Allocator,
    payloads: []const AttachmentPayload,
    accept: []const []const u8,
) Allocator.Error![]const AttachmentPayload {
    if (payloads.len == 0) return &.{};
    const out = try gpa.alloc(AttachmentPayload, payloads.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |item| item.deinit(gpa);
        gpa.free(out);
    }
    for (payloads) |payload| {
        out[built] = switch (payload) {
            .image => |img| .{ .image = try owned.dupe(gpa, img) },
            .paste => |text| .{ .paste = try gpa.dupe(u8, text) },
            .reference => |ref| blk: {
                var head = ref;
                const body = ref.shown().body orelse &.{};
                head.body = &.{};
                if (head.presentation) |*setting| {
                    if (setting.* == .shown) setting.shown.body = null;
                }
                var copy = try head.dupe(gpa);
                errdefer copy.deinit(gpa);
                if (body.len > 0) {
                    const negotiated = try content.negotiateBody(gpa, body, accept);
                    if (copy.presentation) |*setting| {
                        setting.shown.body = negotiated;
                    } else {
                        copy.body = negotiated;
                    }
                }
                break :blk .{ .reference = copy };
            },
        };
        built += 1;
    }
    return out;
}

/// Duplicates `items` into `gpa`.
pub fn dupeSubmitted(gpa: Allocator, items: []const PromptAttachment) Allocator.Error![]const PromptAttachment {
    return owned.dupe(gpa, items);
}

/// Frees `items` owned by `gpa`.
pub fn deinitSubmitted(gpa: Allocator, items: []const PromptAttachment) void {
    owned.deinit(gpa, items);
}

/// Duplicates `items` into `gpa`.
pub fn dupeOccurrences(
    gpa: Allocator,
    items: []const AttachmentOccurrence,
) Allocator.Error![]const AttachmentOccurrence {
    return owned.dupe(gpa, items);
}

/// Frees `items` owned by `gpa`.
pub fn deinitOccurrences(gpa: Allocator, items: []const AttachmentOccurrence) void {
    owned.deinit(gpa, items);
}

/// Duplicates `items` into `gpa`.
pub fn dupePayloads(gpa: Allocator, items: []const AttachmentPayload) Allocator.Error![]const AttachmentPayload {
    return owned.dupe(gpa, items);
}

/// Frees `items` owned by `gpa`.
pub fn deinitPayloads(gpa: Allocator, items: []const AttachmentPayload) void {
    owned.deinit(gpa, items);
}

/// Converts direct image slices into unpositioned `AttachmentOccurrence` and
/// `AttachmentPayload` slices for tests and legacy journal hydration.
pub fn fromImages(
    gpa: Allocator,
    images: []const content.Image,
) Allocator.Error!struct {
    occurrences: []const AttachmentOccurrence,
    payloads: []const AttachmentPayload,
} {
    if (images.len == 0) return .{ .occurrences = &.{}, .payloads = &.{} };
    const occurrences = try gpa.alloc(AttachmentOccurrence, images.len);
    errdefer gpa.free(occurrences);
    const payloads = try gpa.alloc(AttachmentPayload, images.len);
    var built: usize = 0;
    errdefer {
        for (payloads[0..built]) |payload| payload.deinit(gpa);
        gpa.free(payloads);
    }
    for (images, 0..) |img, i| {
        payloads[i] = .{ .image = try owned.dupe(gpa, img) };
        occurrences[i] = .{ .range = null, .payload = @intCast(i) };
        built += 1;
    }
    return .{ .occurrences = occurrences, .payloads = payloads };
}

/// Counts all image payloads (direct images and image-valued references).
pub fn countImages(payloads: []const AttachmentPayload) usize {
    var count: usize = 0;
    for (payloads) |payload| switch (payload) {
        .image => count += 1,
        .reference => |ref| {
            count += ref.content.imageCount();
        },
        .paste => {},
    };
    return count;
}

const testing = std.testing;

test "validateByteRange accepts UTF-8 boundaries and rejects invalid ranges" {
    const text = "é @x";
    try testing.expectEqual(@as(usize, 5), text.len);
    try testing.expect(validateByteRange(text, .{ .start = 3, .end = 5 }));
    try testing.expect(validateByteRange(text, .{ .start = 0, .end = 2 }));
    try testing.expect(!validateByteRange(text, .{ .start = 1, .end = 3 }));
    try testing.expect(!validateByteRange(text, .{ .start = 0, .end = 1 }));
    try testing.expect(!validateByteRange(text, .{ .start = 3, .end = 3 }));
    try testing.expect(!validateByteRange(text, .{ .start = 4, .end = 3 }));
    try testing.expect(!validateByteRange(text, .{ .start = 3, .end = 6 }));
}

test "validateSubmitted checks ranges, overlap, direct images, and required positions" {
    const text = "é @x @y";
    const img: content.Image = .{ .media_type = "image/png", .data = "aGk=" };
    try testing.expectEqual(null, validateSubmitted(text, &.{
        .{ .range = null, .kind = .{ .image = img } },
        .{ .range = .{ .start = 3, .end = 5 }, .kind = .{ .reference = .{ .provider = "file", .value = "x" } } },
        .{ .range = .{ .start = 5, .end = 7 }, .kind = .{ .paste = "pasted" } },
    }));
    try testing.expect(validateSubmitted(text, &.{
        .{ .range = null, .kind = .{ .paste = "pasted" } },
    }) != null);
    try testing.expect(validateSubmitted(text, &.{
        .{ .range = null, .kind = .{ .reference = .{ .provider = "file", .value = "x" } } },
    }) != null);
    try testing.expect(validateSubmitted(text, &.{
        .{ .range = .{ .start = 1, .end = 3 }, .kind = .{ .reference = .{ .provider = "file", .value = "x" } } },
    }) != null);
    try testing.expect(validateSubmitted(text, &.{
        .{ .range = .{ .start = 3, .end = 6 }, .kind = .{ .reference = .{ .provider = "file", .value = "x" } } },
        .{ .range = .{ .start = 5, .end = 7 }, .kind = .{ .reference = .{ .provider = "file", .value = "y" } } },
    }) != null);
    try testing.expect(validateSubmitted(text, &.{
        .{ .range = .{ .start = 5, .end = 3 }, .kind = .{ .paste = "x" } },
    }) != null);
    try testing.expect(validateSubmitted(text, &.{
        .{ .range = .{ .start = 3, .end = 9 }, .kind = .{ .paste = "x" } },
    }) != null);
}

test "rebaseSubmitted and toSubmitted preserve shared payload spelling per occurrence" {
    var submitted = [_]PromptAttachment{
        .{ .range = .{ .start = 3, .end = 5 }, .kind = .{ .reference = .{ .provider = "file", .value = "a.zig" } } },
        .{ .range = null, .kind = .{ .image = .{ .media_type = "image/png", .data = "aGk=" } } },
    };
    rebaseSubmitted(&submitted, 10);
    try testing.expectEqual(ByteRange{ .start = 13, .end = 15 }, submitted[0].range.?);
    try testing.expectEqual(null, submitted[1].range);

    const payloads = [_]AttachmentPayload{
        .{ .reference = .{
            .provider = "file",
            .value = "src/a.zig",
            .display = "./src/a.zig",
            .content = .{ .text = "const x = 1;" },
        } },
        .{ .image = .{ .media_type = "image/png", .data = "aGk=" } },
    };
    const occurrences = [_]AttachmentOccurrence{
        .{ .range = .{ .start = 0, .end = 12 }, .payload = 0, .value = "./src/a.zig" },
        .{ .range = .{ .start = 13, .end = 23 }, .payload = 0, .value = "src/a.zig" },
        .{ .range = null, .payload = 1 },
    };
    const back = try toSubmitted(testing.allocator, &occurrences, &payloads);
    defer deinitSubmitted(testing.allocator, back);
    try testing.expectEqual(@as(usize, 3), back.len);
    try testing.expectEqualStrings("./src/a.zig", back[0].kind.reference.value);
    try testing.expectEqualStrings("src/a.zig", back[1].kind.reference.value);
    try testing.expectEqual(null, back[2].range);
}

test "fromImages and negotiatePayloads survive allocation failures" {
    const imgs = [_]content.Image{.{ .media_type = "image/png", .data = "aGk=" }};
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, list: []const content.Image) !void {
            const built = try fromImages(gpa, list);
            defer deinitOccurrences(gpa, built.occurrences);
            defer deinitPayloads(gpa, built.payloads);
            const neg = try negotiatePayloads(gpa, built.payloads, &.{"text/plain"});
            defer deinitPayloads(gpa, neg);
            const back = try toSubmitted(gpa, built.occurrences, neg);
            defer deinitSubmitted(gpa, back);
        }
    }.run, .{&imgs});
}
