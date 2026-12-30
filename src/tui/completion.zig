//! Pure client-side prompt reference completion controller and annotation
//! edit rules shared by the TUI and tested against `test/prompt_completion_cases.json`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const owned = @import("../base/owned.zig");
const actions = @import("../protocol/actions.zig");
const CompleteItem = actions.CompleteItem;
const CompleteResult = actions.CompleteResult;
const attachments = @import("../protocol/attachments.zig");
const ProviderInfo = attachments.AttachmentProvider;
const ByteRange = attachments.ByteRange;

pub const debounce_ms: i64 = 120;

pub const Annotation = struct {
    range: ByteRange,
    provider: []const u8,
    value: []const u8,
    available: bool = true,

    pub fn deinit(self: Annotation, gpa: Allocator) void {
        gpa.free(self.provider);
        gpa.free(self.value);
    }
};

pub const FetchRequest = struct {
    request_id: u64,
    provider: []const u8,
    query: []const u8,
    base: []const u8,
    agent_id: []const u8,
    providers_epoch: u64,

    pub fn deinit(self: FetchRequest, gpa: Allocator) void {
        gpa.free(self.provider);
        gpa.free(self.query);
        gpa.free(self.base);
        gpa.free(self.agent_id);
    }
};

pub const AcceptOutcome = union(enum) {
    none,
    navigate: struct {
        range: ByteRange,
        replacement: []const u8,
        request: ?FetchRequest,
    },
    commit: struct {
        range: ByteRange,
        replacement: []const u8,
        annotation: ?Annotation,
    },

    pub fn deinit(self: AcceptOutcome, gpa: Allocator) void {
        switch (self) {
            .none => {},
            .navigate => |nav| {
                gpa.free(nav.replacement);
                if (nav.request) |req| req.deinit(gpa);
            },
            .commit => |com| {
                gpa.free(com.replacement);
                if (com.annotation) |ann| ann.deinit(gpa);
            },
        }
    }
};

pub const Session = struct {
    provider: []const u8,
    prefix: []const u8,
    can_complete: bool,
    can_resolve: bool,
    range: ByteRange,
    query: []const u8,
    base: []const u8,
    items: []const CompleteItem = &.{},
    filtered: []usize = &.{},
    separators: []const []const u8 = &.{},
    incomplete: bool = false,
    loading: bool = false,
    selected: usize = 0,
    active_request_id: u64 = 0,
    pending_due_ms: ?i64 = null,
    requested_query: []const u8 = "",

    pub fn deinit(self: *Session, gpa: Allocator) void {
        gpa.free(self.provider);
        gpa.free(self.prefix);
        gpa.free(self.query);
        gpa.free(self.base);
        owned.deinit(gpa, self.items);
        gpa.free(self.filtered);
        owned.deinit(gpa, self.separators);
        gpa.free(self.requested_query);
        self.* = undefined;
    }
};

pub const Controller = struct {
    gpa: Allocator,
    agent_id: []const u8 = &.{},
    providers_epoch: u64 = 0,
    next_request_id: u64 = 1,
    session: ?Session = null,

    pub fn init(gpa: Allocator) Controller {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Controller) void {
        self.dismiss();
        if (self.agent_id.len > 0) self.gpa.free(self.agent_id);
        self.* = undefined;
    }

    pub fn setAgent(self: *Controller, agent_id: []const u8) Allocator.Error!void {
        if (std.mem.eql(u8, self.agent_id, agent_id)) return;
        const copy = if (agent_id.len > 0) try self.gpa.dupe(u8, agent_id) else &.{};
        if (self.agent_id.len > 0) self.gpa.free(self.agent_id);
        self.agent_id = copy;
        self.dismiss();
    }

    pub fn syncProviders(self: *Controller, providers: []const ProviderInfo, annotations: []Annotation) void {
        self.providers_epoch += 1;
        self.dismiss();
        for (annotations) |*ann| {
            ann.available = hasResolvableProvider(providers, ann.provider);
        }
    }

    pub fn dismiss(self: *Controller) void {
        if (self.session) |*sess| {
            sess.deinit(self.gpa);
            self.session = null;
        }
    }

    pub fn moveSelection(self: *Controller, delta: isize) void {
        const sess = if (self.session) |*s| s else return;
        if (sess.filtered.len == 0) return;
        const len: isize = @intCast(sess.filtered.len);
        const cur: isize = @intCast(sess.selected);
        sess.selected = @intCast(@mod(cur + delta, len));
    }

    pub fn setSelected(self: *Controller, index: usize) void {
        const sess = if (self.session) |*s| s else return;
        if (sess.filtered.len == 0) {
            sess.selected = 0;
            return;
        }
        sess.selected = @min(index, sess.filtered.len - 1);
    }

    pub fn failRequest(self: *Controller, request_id: u64) void {
        const sess = if (self.session) |*s| s else return;
        if (sess.active_request_id == request_id) sess.loading = false;
    }

    pub fn onTextChanged(
        self: *Controller,
        text: []const u8,
        cursor_utf8: usize,
        providers: []const ProviderInfo,
        now_ms: i64,
    ) Allocator.Error!?FetchRequest {
        if (self.session) |*sess| {
            if (try self.matchActiveSpaceQuery(sess, text, cursor_utf8, now_ms)) |res| {
                return res;
            }
        }
        const found = detectToken(text, cursor_utf8, providers) orelse {
            self.dismiss();
            return null;
        };
        const prov = found.provider;
        const query = text[found.range.start + prov.prefix.len .. found.range.end];
        if (self.session) |*sess| {
            const same_provider = std.mem.eql(u8, sess.provider, prov.name);
            const same_start = sess.range.start == found.range.start;
            if (same_provider and same_start) {
                return self.updateActiveSession(sess, found.range, query, now_ms);
            }
        }
        return self.startSession(prov, found.range, query);
    }

    fn matchActiveSpaceQuery(
        self: *Controller,
        sess: *Session,
        text: []const u8,
        cursor_utf8: usize,
        now_ms: i64,
    ) Allocator.Error!??FetchRequest {
        if (cursor_utf8 > text.len) return null;
        const start: usize = sess.range.start;
        if (start + sess.prefix.len > text.len) return null;
        if (cursor_utf8 < start + sess.prefix.len) return null;
        if (!std.mem.startsWith(u8, text[start..], sess.prefix)) return null;
        if (std.mem.findAny(u8, text[start..cursor_utf8], "\n\r") != null) return null;
        if (std.mem.findAny(u8, text[start..cursor_utf8], " \t") == null) return null;
        var end = cursor_utf8;
        while (end < text.len and !isTokenBoundary(text[end])) end += 1;
        const ext_query = text[start + sess.prefix.len .. end];
        const keep = !sess.can_complete or sess.incomplete or hasAnyMatch(sess, ext_query);
        if (!keep) return null;
        const ext_range: ByteRange = .{ .start = @intCast(start), .end = @intCast(end) };
        return try self.updateActiveSession(sess, ext_range, ext_query, now_ms);
    }

    pub fn tick(self: *Controller, now_ms: i64) Allocator.Error!?FetchRequest {
        const sess = if (self.session) |*s| s else return null;
        const due = sess.pending_due_ms orelse return null;
        if (now_ms < due) return null;
        sess.pending_due_ms = null;
        return try self.issueRequest(sess, sess.query);
    }

    pub fn onReply(
        self: *Controller,
        request_id: u64,
        agent_id: []const u8,
        providers_epoch: u64,
        base: []const u8,
        result: CompleteResult,
    ) Allocator.Error!bool {
        const sess = if (self.session) |*s| s else return false;
        if (request_id != sess.active_request_id) return false;
        if (providers_epoch != self.providers_epoch) return false;
        if (!std.mem.eql(u8, agent_id, self.agent_id)) return false;
        if (!std.mem.eql(u8, base, sess.base)) return false;

        errdefer self.dismiss();
        const current = baseOfQuery(sess.query, result.separators);
        const requested = baseOfQuery(sess.requested_query, result.separators);
        const new_base = try self.gpa.dupe(u8, current);
        self.gpa.free(sess.base);
        sess.base = new_base;
        const separators = try owned.dupe(self.gpa, result.separators);
        owned.deinit(self.gpa, sess.separators);
        sess.separators = separators;
        clearCandidates(self.gpa, sess);
        if (!std.mem.eql(u8, requested, current) or
            (result.incomplete and !std.mem.eql(u8, sess.requested_query, sess.query)))
        {
            sess.pending_due_ms = 0;
            return false;
        }
        sess.items = try owned.dupe(self.gpa, result.items);
        sess.incomplete = result.incomplete;
        sess.loading = false;
        try refilter(self.gpa, sess);
        return true;
    }

    pub fn accept(self: *Controller) Allocator.Error!AcceptOutcome {
        const sess = if (self.session) |*s| s else return .none;
        if (sess.filtered.len == 0) {
            if (sess.loading) return .none;
            self.dismiss();
            return .none;
        }
        const orig_range = sess.range;
        const item = sess.items[sess.filtered[sess.selected]];
        const replacement = try self.gpa.print("{s}{s}", .{ sess.prefix, item.value });
        errdefer self.gpa.free(replacement);
        const end_range: ByteRange = .{
            .start = orig_range.start,
            .end = orig_range.start + @as(u32, @intCast(replacement.len)),
        };
        if (endsWithSeparator(item.value, sess.separators)) {
            {
                const new_base = try self.gpa.dupe(u8, item.value);
                errdefer self.gpa.free(new_base);
                const new_query = try self.gpa.dupe(u8, item.value);
                self.gpa.free(sess.base);
                self.gpa.free(sess.query);
                sess.base = new_base;
                sess.query = new_query;
            }
            sess.range = end_range;
            sess.pending_due_ms = null;
            clearCandidates(self.gpa, sess);
            const req = if (sess.can_complete) try self.issueRequest(sess, sess.query) else null;
            return .{ .navigate = .{ .range = orig_range, .replacement = replacement, .request = req } };
        }
        const ann: ?Annotation = if (sess.can_resolve) try owned.dupe(self.gpa, Annotation{
            .range = end_range,
            .provider = sess.provider,
            .value = item.value,
            .available = true,
        }) else null;
        self.dismiss();
        return .{ .commit = .{ .range = orig_range, .replacement = replacement, .annotation = ann } };
    }

    fn startSession(
        self: *Controller,
        prov: ProviderInfo,
        range: ByteRange,
        query: []const u8,
    ) Allocator.Error!?FetchRequest {
        self.dismiss();
        var sess = try owned.dupe(self.gpa, Session{
            .provider = prov.name,
            .prefix = prov.prefix,
            .can_complete = prov.can_complete,
            .can_resolve = prov.can_resolve,
            .range = range,
            .query = query,
            .base = "",
        });
        errdefer sess.deinit(self.gpa);
        if (!prov.can_complete and prov.can_resolve) {
            try setLocalAttachItem(self.gpa, &sess);
            self.session = sess;
            return null;
        }
        const req = try self.issueRequest(&sess, query);
        self.session = sess;
        return req;
    }

    fn updateActiveSession(
        self: *Controller,
        sess: *Session,
        range: ByteRange,
        query: []const u8,
        now_ms: i64,
    ) Allocator.Error!?FetchRequest {
        const query_copy = try self.gpa.dupe(u8, query);
        self.gpa.free(sess.query);
        sess.query = query_copy;
        sess.range = range;
        if (!sess.can_complete and sess.can_resolve) {
            try setLocalAttachItem(self.gpa, sess);
            return null;
        }
        const new_base = baseOfQuery(query, sess.separators);
        if (!std.mem.eql(u8, new_base, sess.base)) {
            const base_copy = try self.gpa.dupe(u8, new_base);
            self.gpa.free(sess.base);
            sess.base = base_copy;
            sess.pending_due_ms = null;
            clearCandidates(self.gpa, sess);
            return try self.issueRequest(sess, query);
        }
        if (!sess.incomplete) {
            try refilter(self.gpa, sess);
            return null;
        }
        clearCandidates(self.gpa, sess);
        sess.incomplete = true;
        sess.active_request_id = 0;
        sess.loading = true;
        sess.pending_due_ms = now_ms + debounce_ms;
        return null;
    }

    fn issueRequest(self: *Controller, sess: *Session, query: []const u8) Allocator.Error!FetchRequest {
        const req_id = self.next_request_id;
        self.next_request_id += 1;
        sess.active_request_id = req_id;
        sess.loading = true;
        const requested = try self.gpa.dupe(u8, query);
        self.gpa.free(sess.requested_query);
        sess.requested_query = requested;
        return owned.dupe(self.gpa, FetchRequest{
            .request_id = req_id,
            .provider = sess.provider,
            .query = query,
            .base = sess.base,
            .agent_id = self.agent_id,
            .providers_epoch = self.providers_epoch,
        });
    }
};

const Detected = struct {
    provider: ProviderInfo,
    range: ByteRange,
};

fn detectToken(text: []const u8, cursor_utf8: usize, providers: []const ProviderInfo) ?Detected {
    if (cursor_utf8 > text.len or providers.len == 0) return null;
    var start = cursor_utf8;
    while (start > 0 and !isTokenBoundary(text[start - 1])) start -= 1;
    var end = cursor_utf8;
    while (end < text.len and !isTokenBoundary(text[end])) end += 1;
    const token = text[start..end];
    var best: ?ProviderInfo = null;
    for (providers) |prov| {
        if (!prov.can_complete and !prov.can_resolve) continue;
        if (!std.mem.startsWith(u8, token, prov.prefix)) continue;
        if (best) |prev| {
            if (prov.prefix.len <= prev.prefix.len) continue;
        }
        best = prov;
    }
    const prov = best orelse return null;
    if (cursor_utf8 < start + prov.prefix.len) return null;
    if (std.mem.eql(u8, prov.prefix, "@") and token.len > 1 and token[1] == '{') return null;
    return .{
        .provider = prov,
        .range = .{ .start = @intCast(start), .end = @intCast(end) },
    };
}

fn isTokenBoundary(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn baseOfQuery(query: []const u8, separators: []const []const u8) []const u8 {
    var best_end: usize = 0;
    for (separators) |sep| {
        if (sep.len == 0) continue;
        if (std.mem.findLast(u8, query, sep)) |idx| {
            const after = idx + sep.len;
            if (after > best_end) best_end = after;
        }
    }
    return query[0..best_end];
}

fn endsWithSeparator(value: []const u8, separators: []const []const u8) bool {
    for (separators) |sep| {
        if (sep.len > 0 and std.mem.endsWith(u8, value, sep)) return true;
    }
    return false;
}

fn clearCandidates(gpa: Allocator, sess: *Session) void {
    owned.deinit(gpa, sess.items);
    sess.items = &.{};
    gpa.free(sess.filtered);
    sess.filtered = &.{};
    sess.selected = 0;
    sess.incomplete = false;
}

fn componentOf(value: []const u8, base: []const u8) []const u8 {
    if (base.len > 0 and std.mem.startsWith(u8, value, base)) return value[base.len..];
    return value;
}

fn filterOf(query: []const u8, base: []const u8) []const u8 {
    if (base.len <= query.len and std.mem.startsWith(u8, query, base)) return query[base.len..];
    return query;
}

fn hasAnyMatch(sess: *const Session, query: []const u8) bool {
    const filter = filterOf(query, sess.base);
    for (sess.items) |item| {
        const component = componentOf(item.value, sess.base);
        if (fuzzyScore(component, filter) != null) return true;
        if (item.label) |label| {
            if (fuzzyScore(label, filter) != null) return true;
        }
    }
    return false;
}

fn refilter(gpa: Allocator, sess: *Session) Allocator.Error!void {
    const filter = filterOf(sess.query, sess.base);
    var indices: std.ArrayList(usize) = .empty;
    errdefer indices.deinit(gpa);
    var exact: ?usize = null;
    var best_idx: ?usize = null;
    var best_score: i32 = std.math.minInt(i32);
    for (sess.items, 0..) |item, i| {
        const component = componentOf(item.value, sess.base);
        const score = if (filter.len == 0)
            0
        else
            fuzzyScore(component, filter) orelse if (item.label) |label|
                fuzzyScore(label, filter)
            else
                null;
        const matched_score = score orelse continue;
        const filtered_pos = indices.items.len;
        if (std.mem.eql(u8, item.value, sess.query)) exact = filtered_pos;
        if (filter.len > 0 and matched_score > best_score) {
            best_score = matched_score;
            best_idx = filtered_pos;
        }
        try indices.append(gpa, i);
    }
    const filtered = try indices.toOwnedSlice(gpa);
    gpa.free(sess.filtered);
    sess.filtered = filtered;
    sess.selected = exact orelse best_idx orelse 0;
}

fn setLocalAttachItem(gpa: Allocator, sess: *Session) Allocator.Error!void {
    if (sess.query.len == 0) return clearCandidates(gpa, sess);
    const label = try gpa.print("Attach {s}{s}", .{ sess.prefix, sess.query });
    errdefer gpa.free(label);
    const value = try gpa.dupe(u8, sess.query);
    errdefer gpa.free(value);
    const items = try gpa.alloc(CompleteItem, 1);
    errdefer gpa.free(items);
    items[0] = .{ .value = value, .label = label };
    const filtered = try gpa.alloc(usize, 1);
    filtered[0] = 0;
    owned.deinit(gpa, sess.items);
    gpa.free(sess.filtered);
    sess.items = items;
    sess.filtered = filtered;
    sess.selected = 0;
    sess.incomplete = false;
    sess.loading = false;
}

fn fuzzyScore(haystack: []const u8, needle: []const u8) ?i32 {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    if (std.ascii.eqlIgnoreCase(haystack, needle)) return 10_000;
    var score: i32 = 0;
    var h: usize = 0;
    var prev_match: ?usize = null;
    for (needle) |raw_n| {
        const n = std.ascii.toLower(raw_n);
        var found: ?usize = null;
        while (h < haystack.len) : (h += 1) {
            if (std.ascii.toLower(haystack[h]) == n) {
                found = h;
                h += 1;
                break;
            }
        }
        const idx = found orelse return null;
        score += 1;
        if (prev_match) |prev| {
            if (idx == prev + 1) {
                score += 8;
            } else {
                score -= @min(@as(i32, @intCast(idx - prev - 1)), 4);
            }
        } else if (idx == 0) {
            score += 10;
        }
        if (idx > 0 and isWordSep(haystack[idx - 1])) score += 5;
        prev_match = idx;
    }
    score -= @min(@as(i32, @intCast(haystack.len - needle.len)), 16);
    return score;
}

fn isWordSep(byte: u8) bool {
    return byte == '/' or byte == '-' or byte == '_' or byte == '.' or byte == ' ' or byte == ':';
}

pub fn hasResolvableProvider(providers: []const ProviderInfo, name: []const u8) bool {
    for (providers) |prov| {
        if (std.mem.eql(u8, prov.name, name)) return prov.can_resolve;
    }
    return false;
}

/// Updates annotations after `prev` changes to `next`. Edits at the left edge
/// shift, edits at the right edge keep, and edits inside remove the annotation.
pub fn applyEdit(
    gpa: Allocator,
    prev: []const u8,
    next: []const u8,
    annotations: []Annotation,
) Allocator.Error![]Annotation {
    if (std.mem.eql(u8, prev, next) or annotations.len == 0) {
        return gpa.dupe(Annotation, annotations);
    }
    var prefix: usize = 0;
    const min_len = @min(prev.len, next.len);
    while (prefix < min_len and prev[prefix] == next[prefix]) prefix += 1;
    var suffix: usize = 0;
    while (suffix < min_len - prefix and prev[prev.len - 1 - suffix] == next[next.len - 1 - suffix]) {
        suffix += 1;
    }
    const edit_start = prefix;
    const edit_end = prev.len - suffix;
    const inserted = (next.len - suffix) - prefix;
    const delta: isize = @as(isize, @intCast(inserted)) - @as(isize, @intCast(edit_end - edit_start));
    const is_insert = edit_start == edit_end;

    var out: std.ArrayList(Annotation) = .empty;
    errdefer out.deinit(gpa);
    for (annotations) |ann| {
        if (ann.range.end < edit_start or (ann.range.end == edit_start and edit_start != ann.range.start)) {
            if (is_insert or ann.range.end <= edit_start) {
                try out.append(gpa, ann);
                continue;
            }
        }
        if (ann.range.start > edit_end or (ann.range.start == edit_end and !is_insert)) {
            try out.append(gpa, shifted(ann, delta));
            continue;
        }
        if (is_insert and ann.range.start == edit_start) {
            try out.append(gpa, shifted(ann, delta));
            continue;
        }
        ann.deinit(gpa);
    }
    return out.toOwnedSlice(gpa);
}

fn shifted(ann: Annotation, delta: isize) Annotation {
    const start: u32 = @intCast(@as(isize, @intCast(ann.range.start)) + delta);
    const end: u32 = @intCast(@as(isize, @intCast(ann.range.end)) + delta);
    return .{
        .range = .{ .start = start, .end = end },
        .provider = ann.provider,
        .value = ann.value,
        .available = ann.available,
    };
}

pub fn restoreAnnotations(
    gpa: Allocator,
    text: []const u8,
    items: []const attachments.PromptAttachment,
    providers: []const ProviderInfo,
) Allocator.Error![]Annotation {
    var out: std.ArrayList(Annotation) = .empty;
    errdefer {
        for (out.items) |ann| ann.deinit(gpa);
        out.deinit(gpa);
    }
    for (items) |item| {
        const ref = switch (item.kind) {
            .reference => |r| r,
            .image, .paste => continue,
        };
        const range = item.range orelse continue;
        if (!attachments.validateByteRange(text, range)) continue;
        const prov_copy = try gpa.dupe(u8, ref.provider);
        errdefer gpa.free(prov_copy);
        const val_copy = try gpa.dupe(u8, ref.value);
        errdefer gpa.free(val_copy);
        try out.append(gpa, .{
            .range = range,
            .provider = prov_copy,
            .value = val_copy,
            .available = hasResolvableProvider(providers, ref.provider),
        });
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

const shared_cases_json = @import("std").mem.trim(u8,
    \\{
    \\  "file": "test/prompt_completion_cases.json"
    \\}
, "\n");

const CaseFile = struct {
    debounce_ms: i64,
    providers: []const ProviderInfo,
    trigger_cases: []const TriggerCase,
    edit_cases: []const EditCase,

    const ReplySpec = struct {
        items: []const CompleteItem,
        separators: []const []const u8 = &.{},
        incomplete: bool = false,
    };

    const AnnSpec = struct {
        range: ByteRange,
        provider: []const u8,
        value: []const u8,
    };

    const TriggerCase = struct {
        name: []const u8,
        text: []const u8,
        cursor_utf8: usize,
        expect_active: bool,
        expect_provider: ?[]const u8 = null,
        expect_query: ?[]const u8 = null,
        expect_range: ?ByteRange = null,
        expect_request: bool = false,
        expect_local_label: ?[]const u8 = null,
        reply: ?ReplySpec = null,
        expect_selected: ?usize = null,
        action: ?[]const u8 = null,
        expect_text: ?[]const u8 = null,
        expect_annotation: ?AnnSpec = null,
        expect_navigated: bool = false,
        expect_next_query: ?[]const u8 = null,
        expect_next_base: ?[]const u8 = null,
        skip_accept: bool = false,
    };

    const EditCase = struct {
        name: []const u8,
        prev: []const u8,
        next: []const u8,
        annotations: []const AnnSpec,
        expect: []const AnnSpec,
    };
};

test "completion controller passes all shared prompt_completion_cases.json cases" {
    _ = shared_cases_json;
    const gpa = testing.allocator;
    const io = testing.io;
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, "test/prompt_completion_cases.json", gpa, .limited(256 * 1024));
    defer gpa.free(raw);
    const parsed = try std.json.parseFromSlice(CaseFile, gpa, raw, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const providers = parsed.value.providers;

    for (parsed.value.trigger_cases) |tc| {
        var ctrl: Controller = .init(gpa);
        defer ctrl.deinit();
        try ctrl.setAgent("a");
        const req = try ctrl.onTextChanged(tc.text, tc.cursor_utf8, providers, 0);
        defer if (req) |r| r.deinit(gpa);
        if (!tc.expect_active) {
            try testing.expectEqual(@as(?Session, null), ctrl.session);
            continue;
        }
        const sess = &(ctrl.session orelse return error.TestUnexpectedResult);
        try testing.expectEqualStrings(tc.expect_provider.?, sess.provider);
        try testing.expectEqualStrings(tc.expect_query.?, sess.query);
        try testing.expectEqual(tc.expect_range.?, sess.range);
        try testing.expectEqual(tc.expect_request, req != null);
        if (tc.expect_local_label) |label| {
            try testing.expectEqualStrings(label, sess.items[0].label.?);
        }
        if (tc.reply) |reply| {
            const r = req orelse return error.TestUnexpectedResult;
            try testing.expect(try ctrl.onReply(r.request_id, r.agent_id, r.providers_epoch, r.base, .{
                .items = reply.items,
                .separators = reply.separators,
                .incomplete = reply.incomplete,
            }));
        }
        if (tc.expect_selected) |sel| try testing.expectEqual(sel, sess.selected);
        if (tc.skip_accept or tc.action == null) continue;
        if (std.mem.eql(u8, tc.action.?, "dismiss")) {
            ctrl.dismiss();
            try testing.expectEqual(@as(?Session, null), ctrl.session);
            continue;
        }
        const outcome = try ctrl.accept();
        defer outcome.deinit(gpa);
        switch (outcome) {
            .navigate => |nav| {
                try testing.expect(tc.expect_navigated);
                try testing.expectEqual(tc.expect_range.?, nav.range);
                try testing.expectEqualStrings(tc.expect_next_query.?, nav.request.?.query);
                try testing.expectEqualStrings(tc.expect_next_base.?, nav.request.?.base);
            },
            .commit => |com| {
                try testing.expect(!tc.expect_navigated);
                if (tc.expect_annotation) |ea| {
                    const ann = com.annotation orelse return error.TestUnexpectedResult;
                    try testing.expectEqual(ea.range, ann.range);
                    try testing.expectEqualStrings(ea.provider, ann.provider);
                    try testing.expectEqualStrings(ea.value, ann.value);
                } else {
                    try testing.expectEqual(@as(?Annotation, null), com.annotation);
                }
            },
            .none => return error.TestUnexpectedResult,
        }
    }

    for (parsed.value.edit_cases) |ec| {
        const list = try gpa.alloc(Annotation, ec.annotations.len);
        for (ec.annotations, list) |src, *dst| {
            dst.* = .{
                .range = src.range,
                .provider = try gpa.dupe(u8, src.provider),
                .value = try gpa.dupe(u8, src.value),
            };
        }
        const updated = try applyEdit(gpa, ec.prev, ec.next, list);
        gpa.free(list);
        defer {
            for (updated) |ann| ann.deinit(gpa);
            gpa.free(updated);
        }
        try testing.expectEqual(ec.expect.len, updated.len);
        for (ec.expect, updated) |exp, got| {
            try testing.expectEqual(exp.range, got.range);
            try testing.expectEqualStrings(exp.provider, got.provider);
            try testing.expectEqualStrings(exp.value, got.value);
        }
    }
}

test "completion controller debounces incomplete lists, rejects stale replies, and restores duplicates" {
    const gpa = testing.allocator;
    const providers = [_]ProviderInfo{
        .{ .name = "file", .prefix = "@", .can_complete = true, .can_resolve = true },
    };
    var ctrl: Controller = .init(gpa);
    defer ctrl.deinit();
    try ctrl.setAgent("a");

    const r1 = (try ctrl.onTextChanged("@f", 2, &providers, 0)).?;
    defer r1.deinit(gpa);
    try testing.expect(try ctrl.onReply(r1.request_id, r1.agent_id, r1.providers_epoch, r1.base, .{
        .items = &.{.{ .value = "f1" }},
        .separators = &.{"/"},
        .incomplete = true,
    }));
    try testing.expectEqual(@as(?FetchRequest, null), try ctrl.onTextChanged("@fi", 3, &providers, 10));
    try testing.expectEqual(@as(?FetchRequest, null), try ctrl.tick(129));
    const r2 = (try ctrl.tick(130)).?;
    defer r2.deinit(gpa);
    try testing.expectEqualStrings("fi", r2.query);
    try testing.expectEqual(null, try ctrl.onTextChanged("@fil", 4, &providers, 140));
    try testing.expect(!try ctrl.onReply(r2.request_id, r2.agent_id, r2.providers_epoch, r2.base, .{
        .items = &.{.{ .value = "file" }},
        .separators = &.{"/"},
    }));
    try testing.expect((try ctrl.accept()) == .none);
    const r3 = (try ctrl.tick(260)).?;
    defer r3.deinit(gpa);
    try testing.expectEqualStrings("fil", r3.query);
    try testing.expect(!try ctrl.onReply(r1.request_id, r1.agent_id, r1.providers_epoch, r1.base, .{
        .items = &.{.{ .value = "old" }},
    }));

    var anns = [_]Annotation{.{
        .range = .{ .start = 0, .end = 7 },
        .provider = try gpa.dupe(u8, "file"),
        .value = try gpa.dupe(u8, "a.zig"),
    }};
    defer anns[0].deinit(gpa);
    ctrl.syncProviders(&.{}, &anns);
    try testing.expect(!anns[0].available);
    try testing.expect(!try ctrl.onReply(r2.request_id, r2.agent_id, r2.providers_epoch, r2.base, .{
        .items = &.{.{ .value = "stale" }},
    }));

    const restored = try restoreAnnotations(gpa, "@./a.zig @a.zig", &.{
        .{ .range = .{ .start = 0, .end = 8 }, .kind = .{ .reference = .{ .provider = "file", .value = "./a.zig" } } },
        .{ .range = .{ .start = 9, .end = 15 }, .kind = .{ .reference = .{ .provider = "file", .value = "a.zig" } } },
    }, &providers);
    defer {
        for (restored) |ann| ann.deinit(gpa);
        gpa.free(restored);
    }
    try testing.expectEqual(@as(usize, 2), restored.len);
    try testing.expectEqualStrings("./a.zig", restored[0].value);
    try testing.expectEqualStrings("a.zig", restored[1].value);
}

test "completion controller fuzzy-matches components, guards loading, and keeps matching space queries" {
    const gpa = testing.allocator;
    const providers = [_]ProviderInfo{
        .{ .name = "file", .prefix = "@", .can_complete = true, .can_resolve = true },
    };
    var ctrl: Controller = .init(gpa);
    defer ctrl.deinit();
    try ctrl.setAgent("a");

    const r1 = (try ctrl.onTextChanged("@src/", 5, &providers, 0)).?;
    defer r1.deinit(gpa);
    try testing.expect(ctrl.session.?.loading);
    const blocked = try ctrl.accept();
    defer blocked.deinit(gpa);
    try testing.expect(blocked == .none);
    try testing.expect(ctrl.session != null);

    try testing.expect(try ctrl.onReply(r1.request_id, r1.agent_id, r1.providers_epoch, r1.base, .{
        .items = &.{
            .{ .value = "src/completion.zig" },
            .{ .value = "src/editor.zig" },
            .{ .value = "src/my file.txt" },
        },
        .separators = &.{"/"},
    }));
    try testing.expect(!ctrl.session.?.loading);

    try testing.expectEqual(@as(?FetchRequest, null), try ctrl.onTextChanged("@src/edz", 8, &providers, 10));
    try testing.expectEqual(@as(usize, 1), ctrl.session.?.filtered.len);
    try testing.expectEqualStrings("src/editor.zig", ctrl.session.?.items[ctrl.session.?.filtered[0]].value);

    try testing.expectEqual(@as(?FetchRequest, null), try ctrl.onTextChanged("@src/my ", 8, &providers, 20));
    try testing.expect(ctrl.session != null);
    try testing.expectEqual(@as(usize, 1), ctrl.session.?.filtered.len);
    try testing.expectEqualStrings("src/my file.txt", ctrl.session.?.items[ctrl.session.?.filtered[0]].value);

    try testing.expectEqual(@as(?FetchRequest, null), try ctrl.onTextChanged("@src/nope ", 10, &providers, 30));
    try testing.expectEqual(@as(?Session, null), ctrl.session);
}

test "completion refreshes a directory entered before the first reply" {
    const gpa = testing.allocator;
    const providers = [_]ProviderInfo{.{ .name = "file", .prefix = "@", .can_complete = true, .can_resolve = true }};
    var ctrl: Controller = .init(gpa);
    defer ctrl.deinit();
    const req = (try ctrl.onTextChanged("@", 1, &providers, 0)).?;
    defer req.deinit(gpa);
    try testing.expect(try ctrl.onTextChanged("@src/", 5, &providers, 1) == null);
    _ = try ctrl.onReply(req.request_id, req.agent_id, req.providers_epoch, req.base, .{
        .items = &.{.{ .value = "src/" }},
        .separators = &.{"/"},
    });
    try testing.expectEqual(0, ctrl.session.?.filtered.len);
    const next = try ctrl.tick(200) orelse return error.TestUnexpectedResult;
    defer next.deinit(gpa);
    try testing.expectEqualStrings("src/", next.query);
}

test "completion cannot attach an empty value" {
    var ctrl: Controller = .init(testing.allocator);
    defer ctrl.deinit();
    _ = try ctrl.onTextChanged("~", 1, &.{.{
        .name = "task",
        .prefix = "~",
        .can_complete = false,
        .can_resolve = true,
    }}, 0);
    try testing.expectEqual(0, ctrl.session.?.filtered.len);
}

test "completion owns its buffers across allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var ctrl: Controller = .init(gpa);
            defer ctrl.deinit();
            try ctrl.setAgent("a");
            const providers = [_]ProviderInfo{.{
                .name = "file",
                .prefix = "@",
                .can_complete = true,
                .can_resolve = true,
            }};
            const req = (try ctrl.onTextChanged("@s", 2, &providers, 0)).?;
            defer req.deinit(gpa);
            _ = try ctrl.onReply(req.request_id, req.agent_id, req.providers_epoch, req.base, .{
                .items = &.{.{ .value = "src/", .label = "src" }},
                .separators = &.{"/"},
            });
            const nav = try ctrl.accept();
            defer nav.deinit(gpa);
            const r = nav.navigate.request.?;
            _ = try ctrl.onReply(r.request_id, r.agent_id, r.providers_epoch, r.base, .{
                .items = &.{.{ .value = "src/a" }},
            });
            const done = try ctrl.accept();
            defer done.deinit(gpa);
        }
    }.run, .{});
}
