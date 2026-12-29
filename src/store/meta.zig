//! Session metadata patch parsing, validation, filtering, summary projection,
//! and in-RAM summary cache for fast `GET /sessions` listing (`#49`, `#52`).

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

/// Maximum UTF-8 byte lengths enforced on session metadata fields.
pub const max_title_len: usize = 160;
/// Maximum UTF-8 byte length for `project`.
pub const max_project_len: usize = 96;
/// Maximum UTF-8 byte length for `kind`.
pub const max_kind_len: usize = 48;
/// Maximum UTF-8 byte length for `mode` and `profile`.
pub const max_mode_profile_len: usize = 64;
/// Maximum UTF-8 byte length for `cwd` (`#87`).
pub const max_cwd_len: usize = 4096;

/// Errors returned while validating a `PATCH /sessions/:id` payload.
pub const PatchError = error{
    OutOfMemory,
    InvalidJson,
    InvalidUtf8,
    FieldTooLong,
    InvalidType,
};

/// Tri-state JSON patch field: absent = `keep`, `null` = `clear`, value = `set`.
pub fn FieldPatch(T: type) type {
    return union(enum) {
        keep,
        clear,
        set: T,
    };
}

/// Validated metadata patch applied atomically onto `SessionRefs`.
pub const MetadataPatch = struct {
    title: FieldPatch([]const u8) = .keep,
    title_source: FieldPatch([]const u8) = .keep,
    project: FieldPatch([]const u8) = .keep,
    project_source: FieldPatch([]const u8) = .keep,
    pinned: FieldPatch(bool) = .keep,
    archived: FieldPatch(bool) = .keep,
    kind: FieldPatch([]const u8) = .keep,
    mode: FieldPatch([]const u8) = .keep,
    profile: FieldPatch([]const u8) = .keep,
    cwd: FieldPatch([]const u8) = .keep,
    cwd_notice_pending: FieldPatch(bool) = .keep,
    first_turn_tools: FieldPatch(bool) = .keep,
};

/// Optional query filters for `GET /sessions` (`#49`).
pub const ListFilter = struct {
    project: ?[]const u8 = null,
    archived: ?bool = null,
    pinned: ?bool = null,
    limit: ?usize = null,
    before: ?i64 = null,
};

/// Parses a `PATCH /sessions/:id` JSON object into a tri-state `MetadataPatch`
/// allocated in `arena`. Setting `title` sets `title_source = "manual"`;
/// clearing `title` (`null`) clears `title_source`.
pub fn parsePatchJson(arena: Allocator, raw: []const u8) PatchError!MetadataPatch {
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;
    const parsed = std.json.parseFromSlice(std.json.Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    if (parsed.value != .object) return error.InvalidJson;
    const obj = parsed.value.object;

    var patch: MetadataPatch = .{};
    if (obj.get("title")) |v| {
        patch.title = try parseStrField(arena, v, max_title_len);
        patch.title_source = switch (patch.title) {
            .set => .{ .set = "manual" },
            .clear => .clear,
            .keep => .keep,
        };
    }
    if (obj.get("project")) |v| {
        patch.project = try parseStrField(arena, v, max_project_len);
        patch.project_source = switch (patch.project) {
            .set => .{ .set = "manual" },
            .clear => .clear,
            .keep => .keep,
        };
    }
    if (obj.get("pinned") orelse obj.get("ui_pinned")) |v| {
        patch.pinned = try parseBoolField(v);
    }
    if (obj.get("archived")) |v| {
        patch.archived = try parseBoolField(v);
    }
    if (obj.get("kind")) |v| {
        patch.kind = try parseStrField(arena, v, max_kind_len);
    }
    if (obj.get("mode")) |v| {
        patch.mode = try parseStrField(arena, v, max_mode_profile_len);
    }
    if (obj.get("profile")) |v| {
        patch.profile = try parseStrField(arena, v, max_mode_profile_len);
    }
    if (obj.get("cwd")) |v| {
        switch (v) {
            .string => |s| {
                if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
                if (s.len == 0) return error.InvalidType;
                if (s.len > max_cwd_len) return error.FieldTooLong;
                patch.cwd = .{ .set = try arena.dupe(u8, s) };
            },
            else => return error.InvalidType,
        }
    }
    return patch;
}

fn parseStrField(arena: Allocator, val: std.json.Value, max_len: usize) PatchError!FieldPatch([]const u8) {
    return switch (val) {
        .null => .clear,
        .string => |s| blk: {
            if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len > max_len) return error.FieldTooLong;
            if (trimmed.len == 0) break :blk .clear;
            break :blk .{ .set = try arena.dupe(u8, trimmed) };
        },
        else => error.InvalidType,
    };
}

fn parseBoolField(val: std.json.Value) PatchError!FieldPatch(bool) {
    return switch (val) {
        .null => .clear,
        .bool => |b| .{ .set = b },
        else => error.InvalidType,
    };
}

/// Applies `patch` onto a copy of `refs` WITHOUT modifying `updated_ts` (`#49`, `#57.5`).
/// `updated_ts` always reflects the timestamp of the last conversation node.
pub fn applyPatch(refs: protocol.SessionRefs, patch: MetadataPatch) protocol.SessionRefs {
    var next = refs;
    switch (patch.title) {
        .keep => {},
        .clear => {
            next.title = null;
            next.title_auto_refined = null;
        },
        .set => |v| next.title = v,
    }
    switch (patch.title_source) {
        .keep => {},
        .clear => next.title_source = null,
        .set => |v| next.title_source = v,
    }
    switch (patch.project) {
        .keep => {},
        .clear => next.project = null,
        .set => |v| next.project = v,
    }
    switch (patch.project_source) {
        .keep => {},
        .clear => next.project_source = null,
        .set => |v| next.project_source = v,
    }
    switch (patch.pinned) {
        .keep => {},
        .clear => next.ui_pinned = null,
        .set => |v| next.ui_pinned = v,
    }
    switch (patch.archived) {
        .keep => {},
        .clear => next.archived = null,
        .set => |v| next.archived = v,
    }
    switch (patch.kind) {
        .keep => {},
        .clear => next.kind = null,
        .set => |v| next.kind = v,
    }
    switch (patch.mode) {
        .keep => {},
        .clear => next.mode = null,
        .set => |v| next.mode = v,
    }
    switch (patch.profile) {
        .keep => {},
        .clear => next.profile = null,
        .set => |v| next.profile = v,
    }
    switch (patch.cwd) {
        .keep, .clear => {},
        .set => |v| next.cwd = v,
    }
    switch (patch.cwd_notice_pending) {
        .keep => {},
        .clear => next.cwd_notice_pending = null,
        .set => |v| next.cwd_notice_pending = v,
    }
    switch (patch.first_turn_tools) {
        .keep => {},
        .clear => next.first_turn_tools = null,
        .set => |v| next.first_turn_tools = v,
    }
    return next;
}

/// Returns the timestamp of the last node in `nodes`, falling back to `fallback_ts` (`created_ts`).
pub fn lastNodeTs(nodes: []const protocol.SessionNode, fallback_ts: i64) i64 {
    if (nodes.len == 0) return fallback_ts;
    var i = nodes.len;
    while (i > 0) {
        i -= 1;
        if (nodes[i].ts > 0) return nodes[i].ts;
    }
    return fallback_ts;
}

/// Bounded in-RAM set of session IDs whose `updated_ts` has already been verified/healed
/// against their last node once since store init (`#57.5`).
pub const HealedSet = struct {
    map: std.StringHashMapUnmanaged(void) = .empty,

    /// Releases all owned session ID keys.
    pub fn deinit(self: *HealedSet, gpa: Allocator) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        self.map.deinit(gpa);
    }

    /// Clears all entries (called on vault lock).
    pub fn clear(self: *HealedSet, gpa: Allocator) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        self.map.clearRetainingCapacity();
    }

    /// True if `sid` was already checked/healed.
    pub fn contains(self: *const HealedSet, sid: []const u8) bool {
        return self.map.contains(sid);
    }

    /// Marks `sid` as verified/healed (best-effort, bounded to 4096 entries).
    pub fn mark(self: *HealedSet, gpa: Allocator, sid: []const u8) void {
        if (self.map.contains(sid)) return;
        if (self.map.count() >= 4096) return;
        const dup = gpa.dupe(u8, sid) catch return;
        self.map.put(gpa, dup, {}) catch gpa.free(dup);
    }
};

/// Projects `SessionRefs` into an arena-owned `SessionSummary` (filling defaults for legacy refs).
pub fn summaryFromRefs(
    arena: Allocator,
    sid: []const u8,
    refs: protocol.SessionRefs,
    is_enc: bool,
) Allocator.Error!protocol.SessionSummary {
    return .{
        .id = try arena.dupe(u8, sid),
        .cwd = try arena.dupe(u8, refs.cwd),
        .model = try arena.dupe(u8, refs.model),
        .head = try arena.dupe(u8, refs.head),
        .branch = try arena.dupe(u8, refs.active_branch),
        .node_count = refs.next_seq,
        .created_ts = refs.created_ts,
        .updated_ts = refs.updated_ts orelse refs.created_ts,
        .private = protocol.isPrivateSessionId(sid),
        .encrypted = is_enc,
        .title = if (refs.title) |t| try arena.dupe(u8, t) else null,
        .title_source = if (refs.title_source) |ts| try arena.dupe(u8, ts) else null,
        .project = if (refs.project) |p| try arena.dupe(u8, p) else null,
        .pinned = refs.ui_pinned orelse false,
        .archived = refs.archived orelse false,
        .kind = if (refs.kind) |k| try arena.dupe(u8, k) else null,
        .mode = if (refs.mode) |m| try arena.dupe(u8, m) else null,
        .profile = if (refs.profile) |pr| try arena.dupe(u8, pr) else null,
    };
}

/// Deep-copies one `SessionSummary` into `arena`.
pub fn cloneSummary(arena: Allocator, s: protocol.SessionSummary) Allocator.Error!protocol.SessionSummary {
    return .{
        .id = try arena.dupe(u8, s.id),
        .cwd = try arena.dupe(u8, s.cwd),
        .model = try arena.dupe(u8, s.model),
        .head = try arena.dupe(u8, s.head),
        .branch = try arena.dupe(u8, s.branch),
        .node_count = s.node_count,
        .created_ts = s.created_ts,
        .updated_ts = s.updated_ts,
        .private = s.private,
        .encrypted = s.encrypted,
        .title = if (s.title) |t| try arena.dupe(u8, t) else null,
        .title_source = if (s.title_source) |ts| try arena.dupe(u8, ts) else null,
        .project = if (s.project) |p| try arena.dupe(u8, p) else null,
        .pinned = s.pinned,
        .archived = s.archived,
        .kind = if (s.kind) |k| try arena.dupe(u8, k) else null,
        .mode = if (s.mode) |m| try arena.dupe(u8, m) else null,
        .profile = if (s.profile) |pr| try arena.dupe(u8, pr) else null,
    };
}

/// Returns `true` when `s` satisfies every active predicate in `filter`.
pub fn matchesFilter(s: protocol.SessionSummary, filter: ListFilter) bool {
    if (filter.project) |proj| {
        const sp = s.project orelse return false;
        if (!std.mem.eql(u8, sp, proj)) return false;
    }
    if (filter.archived) |arch| {
        if (s.archived != arch) return false;
    }
    if (filter.pinned) |pin| {
        if (s.pinned != pin) return false;
    }
    if (filter.before) |bef| {
        const ts = if (s.updated_ts > 0) s.updated_ts else s.created_ts;
        if (ts >= bef) return false;
    }
    return true;
}

/// Cleans an LLM-generated auto-title (strips quotes, whitespace, newlines, caps at `max_title_len`).
pub fn sanitizeAutoTitle(gpa: Allocator, raw: []const u8) Allocator.Error!?[]u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n\"'`*#:-");
    if (std.mem.findAny(u8, s, "\r\n")) |nl| s = std.mem.trim(u8, s[0..nl], " \t\"'`");
    if (s.len == 0 or !std.unicode.utf8ValidateSlice(s)) return null;
    if (s.len > max_title_len) {
        // Clip safely on a UTF-8 codepoint boundary.
        var cut = max_title_len;
        while (cut > 0 and (s[cut] & 0xC0) == 0x80) cut -= 1;
        s = std.mem.trimEnd(u8, s[0..cut], " \t");
    }
    if (s.len == 0) return null;
    return try gpa.dupe(u8, s);
}

/// In-RAM cached list of sorted `SessionSummary` entries so listing 1000+ sessions
/// completes in sub-millisecond time while staying 100% RAM-only (dropped on vault lock).
pub const SummaryCache = struct {
    arena: ?std.heap.ArenaAllocator = null,
    items: []const protocol.SessionSummary = &.{},

    /// Drops the cached summaries from RAM.
    pub fn invalidate(self: *SummaryCache) void {
        if (self.arena) |*a| {
            a.deinit();
            self.arena = null;
        }
        self.items = &.{};
    }

    /// Replaces the cache with a newly populated arena and slice.
    pub fn replace(self: *SummaryCache, arena: std.heap.ArenaAllocator, items: []const protocol.SessionSummary) void {
        self.invalidate();
        self.arena = arena;
        self.items = items;
    }
};

test "meta #49: tri-state PATCH parsing, UTF-8/length validation, applyPatch, filter & auto-title sanitize" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const p1 = try parsePatchJson(a, "{\"title\":\"Fix auth\",\"project\":\"tau\",\"pinned\":true}");
    try std.testing.expectEqualStrings("Fix auth", p1.title.set);
    try std.testing.expectEqualStrings("manual", p1.title_source.set);
    try std.testing.expectEqualStrings("tau", p1.project.set);
    try std.testing.expect(p1.pinned.set);
    try std.testing.expect(p1.archived == .keep);

    const base: protocol.SessionRefs = .{
        .head = "n1",
        .pinned = "n1",
        .next_seq = 1,
        .cwd = "/tmp",
        .model = "qwen4",
        .neutrino_ns = "ns",
        .created_ts = 100,
        .updated_ts = 100,
    };
    const r1 = applyPatch(base, p1);
    try std.testing.expectEqualStrings("Fix auth", r1.title.?);
    try std.testing.expectEqualStrings("manual", r1.title_source.?);
    try std.testing.expectEqual(@as(i64, 100), r1.updated_ts.?);

    // Clear title with null, leave project unchanged (absent), updated_ts untouched.
    const p2 = try parsePatchJson(a, "{\"title\":null,\"archived\":true}");
    const r2 = applyPatch(r1, p2);
    try std.testing.expect(r2.title == null);
    try std.testing.expect(r2.title_source == null);
    try std.testing.expectEqualStrings("tau", r2.project.?);
    try std.testing.expect(r2.archived.?);
    try std.testing.expectEqual(@as(i64, 100), r2.updated_ts.?);

    // Invalid UTF-8 rejected.
    try std.testing.expectError(error.InvalidUtf8, parsePatchJson(a, "{\"title\":\"\xff\xfe\"}"));

    // Overlong title rejected.
    const long_title = try a.alloc(u8, max_title_len + 20);
    @memset(long_title, 'a');
    const long_json = try a.print("{{\"title\":\"{s}\"}}", .{long_title});
    try std.testing.expectError(error.FieldTooLong, parsePatchJson(a, long_json));

    // Sanitize auto-title.
    const clean = (try sanitizeAutoTitle(gpa, "  \"Debug Wayland capture\"\nExtra line  ")).?;
    defer gpa.free(clean);
    try std.testing.expectEqualStrings("Debug Wayland capture", clean);
}

test "store #49: metadata preserved across all refs writers (plain, encrypted, private), vault hides encrypted title, manual wins over auto" {
    const store_mod = @import("root.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var st = try store_mod.Store.init(gpa, io, root_path);
    defer st.deinit();

    // 1. Plain session: patch metadata, run appendNode/forkBranch/commitCompact/rollback/setSessionModel -> all keep metadata!
    const plain_sid = try st.createSessionWithMode(root_path, "qwen4", "sys", &.{}, .plain);
    defer gpa.free(plain_sid);
    try st.patchMetadata(plain_sid, .{
        .title = .{ .set = "Secret Plain Title" },
        .title_source = .{ .set = "manual" },
        .project = .{ .set = "proj-a" },
        .pinned = .{ .set = true },
    });
    const n2 = try st.appendNode(plain_sid, .{ .id = "", .kind = .user, .content = "hi" });
    defer gpa.free(n2);
    const br = try st.forkBranch(plain_sid, "exp");
    defer gpa.free(br);
    try st.setSessionModel(plain_sid, "qwen4-big");
    try st.rollback(plain_sid, n2);
    const cc = try st.commitCompact(plain_sid, "sum");
    gpa.free(cc.node_id);
    gpa.free(cc.old_ns);
    gpa.free(cc.new_ns);

    // Manual title is NOT overwritten by auto-title.
    try std.testing.expect(!(try st.setAutoTitleIfNotManual(plain_sid, "Auto Attempt", false)));
    var r_plain = try st.loadRefs(plain_sid);
    defer r_plain.deinit();
    try std.testing.expectEqualStrings("Secret Plain Title", r_plain.refs.title.?);
    try std.testing.expectEqualStrings("manual", r_plain.refs.title_source.?);
    try std.testing.expectEqualStrings("proj-a", r_plain.refs.project.?);
    try std.testing.expect(r_plain.refs.ui_pinned.?);

    // 2. Private session: metadata stays in RAM only (nothing on disk).
    const priv_sid = try st.createSessionWithMode(root_path, "qwen4", "sys", &.{}, .private);
    defer gpa.free(priv_sid);
    try st.patchMetadata(priv_sid, .{ .title = .{ .set = "RAM Only Title" }, .title_source = .{ .set = "manual" } });
    var r_priv = try st.loadRefs(priv_sid);
    defer r_priv.deinit();
    try std.testing.expectEqualStrings("RAM Only Title", r_priv.refs.title.?);

    // 3. Vault-encrypted session: title is encrypted at rest (absent in raw disk files) & locked vault rejects list/patch.
    try st.vaultInit("test-pass-49", "k1", .{ .t = 1, .m = 256, .p = 1 });
    const enc_sid = try st.createSessionWithMode(root_path, "qwen4", "sys", &.{}, .encrypted);
    defer gpa.free(enc_sid);
    try st.patchMetadata(enc_sid, .{
        .title = .{ .set = "TopSecretVaultTitle999" },
        .title_source = .{ .set = "manual" },
        .project = .{ .set = "vault-proj" },
    });
    const enc_refs_path = try gpa.print("{s}/{s}.refs.json.enc", .{ root_path, enc_sid });
    defer gpa.free(enc_refs_path);
    const raw_enc = try std.Io.Dir.cwd().readFileAlloc(io, enc_refs_path, gpa, .limited(1 << 20));
    defer gpa.free(raw_enc);
    try std.testing.expect(std.mem.find(u8, raw_enc, "TopSecretVaultTitle999") == null);

    // Filter query works on decrypted list.
    var filtered = try st.listSessionsFiltered(.{ .project = "vault-proj" });
    defer filtered.deinit();
    try std.testing.expectEqual(@as(usize, 1), filtered.items.len);
    try std.testing.expectEqualStrings("TopSecretVaultTitle999", filtered.items[0].title.?);

    // Locking vault blocks list & patch.
    st.vaultLock();
    try std.testing.expectError(error.VaultLocked, st.listSessions());
    try std.testing.expectError(error.VaultLocked, st.patchMetadata(enc_sid, .{ .pinned = .{ .set = true } }));
}

test "store #57.5: PATCH and auto-title leave updated_ts unchanged; new turn moves it; stale patched sessions heal once on read (plain, encrypted, private)" {
    const store_mod = @import("root.zig");
    const store_io = @import("io.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var st = try store_mod.Store.init(gpa, io, root_path);
    defer st.deinit();

    // Helper: create session, test every PATCH field + auto-title leave updated_ts unchanged, then turn moves it.
    const plain_sid = try st.createSessionWithMode(root_path, "qwen4", "sys", &.{}, .plain);
    defer gpa.free(plain_sid);
    const priv_sid = try st.createSessionWithMode(root_path, "qwen4", "sys", &.{}, .private);
    defer gpa.free(priv_sid);
    try st.vaultInit("pass-57-5", "k1", .{ .t = 1, .m = 256, .p = 1 });
    const enc_sid = try st.createSessionWithMode(root_path, "qwen4", "sys", &.{}, .encrypted);
    defer gpa.free(enc_sid);

    const sids = [_][]const u8{ plain_sid, priv_sid, enc_sid };
    for (sids) |sid| {
        var r0 = try st.loadRefs(sid);
        const orig_ts = r0.refs.updated_ts orelse r0.refs.created_ts;
        try std.testing.expectEqual(r0.refs.created_ts, orig_ts);
        r0.deinit();

        // Simulate older created_ts/node ts by waiting or setting an earlier node timestamp directly:
        // append a node with explicit ts = orig_ts - 1000, wait? Better: check every PATCH preserves orig_ts exactly,
        // and appending a node with explicit ts = orig_ts + 500 moves updated_ts to orig_ts + 500!
        // First patch every single metadata field + auto-title:
        try st.patchMetadata(sid, .{ .title = .{ .set = "Renamed" }, .title_source = .{ .set = "manual" } });
        try st.patchMetadata(sid, .{ .project = .{ .set = "proj-x" } });
        try st.patchMetadata(sid, .{ .pinned = .{ .set = true } });
        try st.patchMetadata(sid, .{ .archived = .{ .set = true } });
        try st.patchMetadata(sid, .{ .kind = .{ .set = "imagine" } });
        try st.patchMetadata(sid, .{ .mode = .{ .set = "chat" } });
        try st.patchMetadata(sid, .{ .profile = .{ .set = "fast" } });
        _ = try st.setAutoTitleIfNotManual(sid, "Forced Auto", true);

        var r_after_patch = try st.loadRefs(sid);
        defer r_after_patch.deinit();
        try std.testing.expectEqual(orig_ts, r_after_patch.refs.updated_ts.?);

        // A new turn node moves updated_ts to the new node's timestamp.
        const future_ts = orig_ts + 1234;
        const nid = try st.appendNode(sid, .{ .id = "", .ts = future_ts, .kind = .user, .content = "new turn" });
        defer gpa.free(nid);
        var r_after_turn = try st.loadRefs(sid);
        defer r_after_turn.deinit();
        try std.testing.expectEqual(future_ts, r_after_turn.refs.updated_ts.?);

        // Patching AFTER the turn still leaves updated_ts at future_ts.
        try st.patchMetadata(sid, .{ .pinned = .{ .set = false } });
        var r_after_pin = try st.loadRefs(sid);
        defer r_after_pin.deinit();
        try std.testing.expectEqual(future_ts, r_after_pin.refs.updated_ts.?);
    }

    // Self-heal test: simulate a pre-#57 plain session whose updated_ts was polluted by an old PATCH!
    {
        var r_cur = try st.loadRefs(plain_sid);
        defer r_cur.deinit();
        const true_ts = r_cur.refs.updated_ts.?;
        var polluted = r_cur.refs;
        polluted.updated_ts = true_ts + 999999;
        try store_io.writeRefsAtomic(gpa, io, root_path, plain_sid, polluted);

        // Fresh Store opens the directory and reads the session -> heals updated_ts back to last node ts!
        var st2 = try store_mod.Store.init(gpa, io, root_path);
        defer st2.deinit();
        try st2.vaultUnlock("pass-57-5", null, null);
        var healed = try st2.loadRefs(plain_sid);
        defer healed.deinit();
        try std.testing.expectEqual(true_ts, healed.refs.updated_ts.?);

        // Verify the healed value was persisted to disk!
        var raw_disk = try store_io.loadRefsFile(gpa, io, root_path, plain_sid);
        defer raw_disk.deinit();
        try std.testing.expectEqual(true_ts, raw_disk.refs.updated_ts.?);
    }
}
