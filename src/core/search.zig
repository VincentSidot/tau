//! Vault-aware cross-session search across titles and message content (`#51`).
//!
//! Reads strictly through `store.Store` (never writes a cleartext index to disk),
//! folds ASCII case and Latin accents (`"desole"` matches `"désolé"`), supports
//! optional linear-time NFA regex (`lisp.regex`), excludes `--private` sessions,
//! returns `error.VaultLocked` (`423`) when locked, and stops early when cancelled.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const lisp = @import("lisp");

const Allocator = std.mem.Allocator;
const SearchHit = protocol.timeline.SearchHit;
const SearchMatchRange = protocol.timeline.SearchMatchRange;

/// Maximum sessions scanned in one bounded pass (`#51`).
pub const max_scan_sessions: usize = 2000;
/// Maximum hits returned per page.
pub const max_page_limit: usize = 100;
/// Default hits per page.
pub const default_page_limit: usize = 25;

/// Optional cancellation probe invoked between scanned sessions.
pub const CancelProbe = struct {
    ctx: *anyopaque,
    isCancelledFn: *const fn (ctx: *anyopaque) bool,
};

/// Query parameters accepted by `searchSessions`.
pub const SearchQuery = struct {
    q: []const u8,
    project: ?[]const u8 = null,
    /// `null` (default) searches titles + user + assistant (never reasoning).
    /// `"tool"` searches tool outputs; `"user"`, `"assistant"`, `"title"` narrow to that kind.
    kind: ?[]const u8 = null,
    from_ts: ?i64 = null,
    to_ts: ?i64 = null,
    limit: usize = default_page_limit,
    cursor: ?[]const u8 = null,
    use_regex: bool = false,
};

/// Arena-owned response returned by `searchSessions`.
pub const OwnedSearchResult = struct {
    arena: std.heap.ArenaAllocator,
    hits: []SearchHit,
    next_cursor: ?[]const u8 = null,

    /// Releases all search hit strings and slice buffers.
    pub fn deinit(self: *OwnedSearchResult) void {
        self.arena.deinit();
    }
};

/// Errors returned by `searchSessions`.
pub const SearchError = store.Error || error{ InvalidQuery, InvalidRegex, InvalidKind };

/// Returns `true` if `kind` is a supported `GET /search?kind=` filter value.
pub fn isValidKind(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "user") or
        std.mem.eql(u8, kind, "assistant") or
        std.mem.eql(u8, kind, "tool") or
        std.mem.eql(u8, kind, "title");
}

/// Searches across stored sessions via `Store` (plain & encrypted, never `--private`,
/// `error.VaultLocked` when locked). Title matches rank first, then recent content hits.
pub fn searchSessions(
    st: *store.Store,
    gpa: Allocator,
    query: SearchQuery,
    cancel: ?CancelProbe,
) SearchError!OwnedSearchResult {
    const trimmed_q = std.mem.trim(u8, query.q, " \t\r\n");
    if (trimmed_q.len == 0) return error.InvalidQuery;
    if (query.kind) |k| {
        if (!isValidKind(k)) return error.InvalidKind;
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    // Compile query once (either stack-allocated linear NFA regex with engine-level
    // ignore_case so `\D`/`\W`/`\S` stay intact, or accent-folded whitespace words).
    var compiled_rx: ?lisp.regex.Regex = null;
    var folded_words: std.ArrayList([]const u8) = .empty;
    defer folded_words.deinit(a);

    if (query.use_regex) {
        compiled_rx = lisp.regex.Regex.compileOpts(trimmed_q, .{ .ignore_case = true }) catch return error.InvalidRegex;
    } else {
        var q_folded: FoldedText = try foldText(a, trimmed_q);
        defer q_folded.deinit(a);
        var tok_it = std.mem.tokenizeAny(u8, q_folded.buf, " \t\r\n");
        while (tok_it.next()) |w| try folded_words.append(a, try a.dupe(u8, w));
        if (folded_words.items.len == 0) return error.InvalidQuery;
    }

    // `listSessionsFiltered` enforces `VaultLocked` (423) and excludes `--private` sessions.
    const filter: store.meta.ListFilter = .{ .project = query.project, .limit = max_scan_sessions };
    var listed = try st.listSessionsFiltered(filter);
    defer listed.deinit();

    const want_limit = std.math.clamp(if (query.limit == 0) default_page_limit else query.limit, 1, max_page_limit);
    const kind_filter = query.kind;
    const include_title = kind_filter == null or std.mem.eql(u8, kind_filter.?, "title");
    const include_content = kind_filter == null or !std.mem.eql(u8, kind_filter.?, "title");

    // Pass 1: collect hits (title matches first, then content matches grouped by session recency).
    var title_hits: std.ArrayList(SearchHit) = .empty;
    defer title_hits.deinit(a);
    var body_hits: std.ArrayList(SearchHit) = .empty;
    defer body_hits.deinit(a);

    for (listed.items) |sum| {
        if (cancel) |cp| if (cp.isCancelledFn(cp.ctx)) break;
        if (protocol.isPrivateSessionId(sum.id)) continue;

        const sess_ts = if (sum.updated_ts > 0) sum.updated_ts else sum.created_ts;
        if (include_title) {
            if (sum.title) |t| {
                const ts_ok = (query.from_ts == null or sess_ts >= query.from_ts.?) and
                    (query.to_ts == null or sess_ts <= query.to_ts.?);
                if (ts_ok) {
                    if (try matchAndSnippet(a, t, folded_words.items, if (compiled_rx) |*rx| rx else null)) |ms| {
                        try title_hits.append(a, .{
                            .session_id = try a.dupe(u8, sum.id),
                            .title = try a.dupe(u8, t),
                            .node_id = null,
                            .kind = "title",
                            .ts = sess_ts,
                            .snippet = ms.snippet,
                            .match_ranges = ms.ranges,
                        });
                    }
                }
            }
        }

        if (!include_content) continue;
        var all = st.loadAllNodes(sum.id) catch |err| switch (err) {
            error.VaultLocked => return error.VaultLocked,
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer all.deinit();

        const title_dup: ?[]const u8 = if (sum.title) |t| try a.dupe(u8, t) else null;
        for (all.nodes) |n| {
            if (!nodeMatchesKindFilter(n.kind, kind_filter)) continue;
            if (query.from_ts) |f| if (n.ts > 0 and n.ts < f) continue;
            if (query.to_ts) |to| if (n.ts > 0 and n.ts > to) continue;
            const text = n.content orelse continue;
            if (text.len == 0) continue;

            if (try matchAndSnippet(a, text, folded_words.items, if (compiled_rx) |*rx| rx else null)) |ms| {
                try body_hits.append(a, .{
                    .session_id = try a.dupe(u8, sum.id),
                    .title = title_dup,
                    .node_id = try a.dupe(u8, n.id),
                    .kind = @tagName(n.kind),
                    .ts = if (n.ts > 0) n.ts else sess_ts,
                    .snippet = ms.snippet,
                    .match_ranges = ms.ranges,
                });
            }
        }
    }

    // Combine title hits first, then content hits; apply stable `<sid>:<node_or_title>` cursor.
    var combined: std.ArrayList(SearchHit) = .empty;
    defer combined.deinit(a);
    try combined.ensureTotalCapacity(a, title_hits.items.len + body_hits.items.len);
    combined.appendSliceAssumeCapacity(title_hits.items);
    combined.appendSliceAssumeCapacity(body_hits.items);

    var start_idx: usize = 0;
    if (query.cursor) |cur| {
        if (cur.len > 0) {
            for (combined.items, 0..) |h, idx| {
                const key = try hitCursorKey(a, h);
                if (std.mem.eql(u8, key, cur)) {
                    start_idx = idx + 1;
                    break;
                }
            }
        }
    }

    const rem = if (start_idx < combined.items.len) combined.items[start_idx..] else &.{};
    const take = @min(rem.len, want_limit);
    const page = try a.alloc(SearchHit, take);
    @memcpy(page, rem[0..take]);
    const next_cur: ?[]const u8 = if (start_idx + take < combined.items.len and take > 0)
        try hitCursorKey(a, page[take - 1])
    else
        null;

    return .{ .arena = arena, .hits = page, .next_cursor = next_cur };
}

fn hitCursorKey(a: Allocator, h: SearchHit) Allocator.Error![]const u8 {
    return a.print("{s}:{s}", .{ h.session_id, h.node_id orelse "title" });
}

fn nodeMatchesKindFilter(kind: protocol.NodeKind, filter: ?[]const u8) bool {
    if (filter) |f| {
        if (std.mem.eql(u8, f, "user")) return kind == .user;
        if (std.mem.eql(u8, f, "assistant")) return kind == .assistant;
        if (std.mem.eql(u8, f, "tool")) return kind == .tool;
        return false;
    }
    // Default: user and assistant content only (reasoning excluded; tool output requires kind=tool).
    return kind == .user or kind == .assistant;
}

/// Case- and Latin-accent-folded text with per-byte mapping back to original UTF-8 offsets.
pub const FoldedText = struct {
    buf: []u8,
    /// For each byte index in `buf`, stores the starting byte offset in the original UTF-8 string.
    orig_off: []usize,

    /// Releases folded text and offset mapping slices.
    pub fn deinit(self: *FoldedText, a: Allocator) void {
        a.free(self.buf);
        a.free(self.orig_off);
    }
};

/// Case- and Latin-accent-folds UTF-8 `input`, tracking exact original byte offsets.
pub fn foldText(a: Allocator, input: []const u8) Allocator.Error!FoldedText {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var offs: std.ArrayList(usize) = .empty;
    errdefer offs.deinit(a);
    try out.ensureTotalCapacity(a, input.len);
    try offs.ensureTotalCapacity(a, input.len);

    var i: usize = 0;
    while (i < input.len) {
        const b = input[i];
        if (b < 0x80) {
            try out.append(a, std.ascii.toLower(b));
            try offs.append(a, i);
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
        if (i + seq_len > input.len) {
            try out.append(a, b);
            try offs.append(a, i);
            i += 1;
            continue;
        }
        const cp: ?u21 = switch (seq_len) {
            2 => std.unicode.utf8Decode2(input[i..][0..2].*) catch null,
            3 => std.unicode.utf8Decode3(input[i..][0..3].*) catch null,
            4 => std.unicode.utf8Decode4(input[i..][0..4].*) catch null,
            else => null,
        };
        if (cp) |codepoint| {
            if (foldLatinCodepoint(codepoint)) |ascii_rep| {
                for (ascii_rep) |ch| {
                    try out.append(a, ch);
                    try offs.append(a, i);
                }
            } else {
                for (input[i .. i + seq_len]) |raw_b| {
                    try out.append(a, raw_b);
                    try offs.append(a, i);
                }
            }
            i += seq_len;
        } else {
            try out.append(a, b);
            try offs.append(a, i);
            i += 1;
        }
    }
    return .{
        .buf = try out.toOwnedSlice(a),
        .orig_off = try offs.toOwnedSlice(a),
    };
}

fn foldLatinCodepoint(cp: u21) ?[]const u8 {
    return switch (cp) {
        0x00C0...0x00C5, 0x00E0...0x00E5 => "a",
        0x00C6, 0x00E6 => "ae",
        0x00C7, 0x00E7 => "c",
        0x00C8...0x00CB, 0x00E8...0x00EB => "e",
        0x00CC...0x00CF, 0x00EC...0x00EF => "i",
        0x00D1, 0x00F1 => "n",
        0x00D2...0x00D6, 0x00D8, 0x00F2...0x00F6, 0x00F8 => "o",
        0x0152, 0x0153 => "oe",
        0x00D9...0x00DC, 0x00F9...0x00FC => "u",
        0x00DD, 0x00FD, 0x00FF, 0x0178 => "y",
        0x00DF => "ss",
        else => null,
    };
}

const SnippetResult = struct {
    snippet: []const u8,
    ranges: []const SearchMatchRange,
};

fn matchAndSnippet(
    a: Allocator,
    original: []const u8,
    words: []const []const u8,
    rx_opt: ?*const lisp.regex.Regex,
) Allocator.Error!?SnippetResult {
    var folded = try foldText(a, original);
    defer folded.deinit(a);

    var raw_ranges: std.ArrayList(SearchMatchRange) = .empty;
    defer raw_ranges.deinit(a);

    if (rx_opt) |rx| {
        const m = rx.find(folded.buf, 0) orelse return null;
        if (m.start >= folded.orig_off.len) return null;
        const orig_start = folded.orig_off[m.start];
        const orig_end = mapFoldedEndToOrig(original, folded.orig_off, m.end);
        try raw_ranges.append(a, .{ .start = orig_start, .end = orig_end });
    } else {
        for (words) |w| {
            const pos = std.mem.find(u8, folded.buf, w) orelse return null;
            if (pos >= folded.orig_off.len) return null;
            const orig_start = folded.orig_off[pos];
            const orig_end = mapFoldedEndToOrig(original, folded.orig_off, pos + w.len);
            try raw_ranges.append(a, .{ .start = orig_start, .end = orig_end });
        }
    }
    if (raw_ranges.items.len == 0) return null;

    // Sort ranges by start offset so snippet window centers around the earliest hit.
    std.mem.sort(SearchMatchRange, raw_ranges.items, {}, struct {
        fn lessThan(_: void, l: SearchMatchRange, r: SearchMatchRange) bool {
            return l.start < r.start;
        }
    }.lessThan);

    const anchor = raw_ranges.items[0].start;
    const raw_win_start: usize = if (anchor > 48) anchor - 48 else 0;
    const raw_win_end: usize = @min(original.len, raw_win_start + 160);
    const win_start = alignUtf8Right(original, raw_win_start);
    const win_end = alignUtf8Left(original, raw_win_end);

    const prefix: []const u8 = if (win_start > 0) "..." else "";
    const suffix: []const u8 = if (win_end < original.len) "..." else "";
    const snip = try a.print("{s}{s}{s}", .{ prefix, original[win_start..win_end], suffix });

    var rel_ranges: std.ArrayList(SearchMatchRange) = .empty;
    errdefer rel_ranges.deinit(a);
    for (raw_ranges.items) |rr| {
        if (rr.end <= win_start or rr.start >= win_end) continue;
        const s = @max(rr.start, win_start) - win_start + prefix.len;
        const e = @min(rr.end, win_end) - win_start + prefix.len;
        if (e > s) try rel_ranges.append(a, .{ .start = s, .end = e });
    }
    return .{
        .snippet = snip,
        .ranges = try rel_ranges.toOwnedSlice(a),
    };
}

fn mapFoldedEndToOrig(original: []const u8, orig_off: []const usize, folded_end: usize) usize {
    if (folded_end == 0) return 0;
    if (folded_end >= orig_off.len) return original.len;
    const next_start = orig_off[folded_end];
    if (next_start > orig_off[folded_end - 1]) return next_start;
    // Inside a multi-char expansion (e.g. `œ` -> `oe`): advance to end of that codepoint.
    const cp_start = orig_off[folded_end - 1];
    const seq_len = std.unicode.utf8ByteSequenceLength(original[cp_start]) catch 1;
    return @min(original.len, cp_start + seq_len);
}

fn alignUtf8Right(s: []const u8, pos_in: usize) usize {
    var p = @min(pos_in, s.len);
    while (p < s.len and (s[p] & 0xC0) == 0x80) : (p += 1) {}
    return p;
}

fn alignUtf8Left(s: []const u8, pos_in: usize) usize {
    var p = @min(pos_in, s.len);
    while (p > 0 and p < s.len and (s[p] & 0xC0) == 0x80) : (p -= 1) {}
    return p;
}

test "searchSessions #51: accents, UTF-8 snippets, encrypted session, locked vault 423, cancel, stable cursor" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var st = try store.Store.init(gpa, io, tmp_path);
    defer st.deinit();
    try st.vaultInit("search-vault-pw", "unit", .{ .t = 1, .m = 64, .p = 1 });

    // 1. Encrypted session with accented French text + multi-byte UTF-8 emojis.
    const sid1 = try st.createSession(tmp_path, "qwen4", "System");
    defer gpa.free(sid1);
    try st.patchMetadata(sid1, .{ .title = .{ .set = "Réunion été — désolé" } });
    const n2 = try st.appendNode(sid1, .{
        .id = "",
        .kind = .user,
        .content = "Préfixe très long 🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀 Je suis vraiment désolé pour le café brûlé hier soir!",
    });
    defer gpa.free(n2);
    const n3 = try st.appendNode(sid1, .{
        .id = "",
        .kind = .assistant,
        .content = "Pas de souci, désolé également.",
        .reasoning = "SECRET_REASONING_NEVER_MATCH",
    });
    defer gpa.free(n3);

    // 2. Private session -> MUST be excluded from search results.
    const priv_sid = try st.createSessionOpts(tmp_path, "qwen4", "System", &.{}, true);
    defer gpa.free(priv_sid);
    const pn2 = try st.appendNode(priv_sid, .{ .id = "", .kind = .user, .content = "Je suis désolé en privé" });
    defer gpa.free(pn2);

    // Accent-insensitive query `"desole"` matches title FIRST, then content hits (never private, never reasoning).
    var res = try searchSessions(&st, gpa, .{ .q = "desole", .limit = 2 }, null);
    defer res.deinit();
    try std.testing.expectEqual(@as(usize, 2), res.hits.len);
    try std.testing.expectEqualStrings("title", res.hits[0].kind);
    try std.testing.expectEqualStrings(sid1, res.hits[0].session_id);
    try std.testing.expectEqualStrings("user", res.hits[1].kind);
    try std.testing.expect(std.unicode.utf8ValidateSlice(res.hits[1].snippet));
    try std.testing.expect(res.next_cursor != null);

    // Append a new node while paginating -> cursor remains stable and fetches the assistant hit!
    const n4 = try st.appendNode(sid1, .{ .id = "", .kind = .user, .content = "Encore un message" });
    defer gpa.free(n4);
    var page2 = try searchSessions(&st, gpa, .{ .q = "desole", .limit = 5, .cursor = res.next_cursor }, null);
    defer page2.deinit();
    try std.testing.expectEqual(@as(usize, 1), page2.hits.len);
    try std.testing.expectEqualStrings("assistant", page2.hits[0].kind);

    // Reasoning is excluded.
    var r_none = try searchSessions(&st, gpa, .{ .q = "SECRET_REASONING_NEVER_MATCH" }, null);
    defer r_none.deinit();
    try std.testing.expectEqual(@as(usize, 0), r_none.hits.len);

    // Regex search works.
    var r_rx = try searchSessions(&st, gpa, .{ .q = "cafe.*brule", .use_regex = true }, null);
    defer r_rx.deinit();
    try std.testing.expectEqual(@as(usize, 1), r_rx.hits.len);

    // Cancel probe stops scan immediately (0 hits).
    const always_cancel = struct {
        fn check(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var r_can = try searchSessions(&st, gpa, .{ .q = "desole" }, .{ .ctx = &dummy, .isCancelledFn = always_cancel.check });
    defer r_can.deinit();
    try std.testing.expectEqual(@as(usize, 0), r_can.hits.len);

    // Locked vault -> error.VaultLocked (423), zero partial answer.
    st.vaultLock();
    try std.testing.expectError(error.VaultLocked, searchSessions(&st, gpa, .{ .q = "desole" }, null));
}
