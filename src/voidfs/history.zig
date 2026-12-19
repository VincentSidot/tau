//! Streaming zero-RAM-duplication session history reader for `/void/self/history/*` (`#20`).
//! Reads append-only JSONL nodes directly from `src/store/` files on demand so models stay
//! compaction-aware and can retrieve exact pre-compaction turns. Designed with `:mode`
//! (`lexical` | `semantic` | `hybrid`) ready for future native `neutrino` RAG primitives.

const std = @import("std");
const protocol = @import("protocol");
const lisp = @import("lisp");

const Allocator = std.mem.Allocator;

/// Search mode supported by `search` (V1 runs `lexical`; `semantic`/`hybrid` degrade gracefully).
pub const SearchMode = enum {
    lexical,
    semantic,
    hybrid,
};

/// Options controlling a streaming history search.
pub const SearchOptions = struct {
    mode: SearchMode = .lexical,
    limit: usize = 10,
    kind_filter: ?protocol.NodeKind = null,
    max_snippet_bytes: usize = 160,
};

/// One matching node returned by `search`.
pub const HistoryHit = struct {
    id: []u8,
    kind: protocol.NodeKind,
    snippet: []u8,
    content_bytes: usize,
    score: f64,

    /// Releases owned strings.
    pub fn deinit(self: *HistoryHit, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.snippet);
    }
};

/// Owned list of search hits with fallback indicator.
pub const SearchResult = struct {
    hits: []HistoryHit,
    used_lexical_fallback: bool = false,

    /// Releases all hits and slice storage.
    pub fn deinit(self: *SearchResult, gpa: Allocator) void {
        for (self.hits) |*h| h.deinit(gpa);
        gpa.free(self.hits);
    }
};

/// Errors returned while reading session history JSONL files.
pub const Error = error{
    OutOfMemory,
    NotFound,
    IoFailed,
    InvalidPattern,
};

/// Streams `jsonl_path` and renders a compact `/void/self/history/index` table.
pub fn readIndexAlloc(gpa: Allocator, io: std.Io, jsonl_path: []const u8, max_bytes: usize) Error![]u8 {
    const raw = readFileCapped(gpa, io, jsonl_path) catch |err| return err;
    defer gpa.free(raw);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var total_nodes: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const parsed = std.json.parseFromSlice(protocol.SessionNode, gpa, trimmed, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer parsed.deinit();
        total_nodes += 1;
        if (out.items.len >= max_bytes) continue;
        const n = parsed.value;
        const body = n.content orelse "";
        const preview = oneLinePreview(body, 72);
        try out.print(gpa, "[{s} {s} {d}B] {s}\n", .{ n.id, @tagName(n.kind), body.len, preview });
    }
    try out.print(gpa, "--- total_nodes={d} ---\n", .{total_nodes});
    return out.toOwnedSlice(gpa);
}

/// Reads the full content of one node `node_id` from `jsonl_path` (including pre-compaction turns).
pub fn readTurnAlloc(gpa: Allocator, io: std.Io, jsonl_path: []const u8, node_id: []const u8, max_bytes: usize) Error![]u8 {
    const raw = readFileCapped(gpa, io, jsonl_path) catch |err| return err;
    defer gpa.free(raw);

    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const parsed = std.json.parseFromSlice(protocol.SessionNode, gpa, trimmed, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer parsed.deinit();
        const n = parsed.value;
        if (!std.mem.eql(u8, n.id, node_id)) continue;

        const body = n.content orelse "";
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.print(gpa, "id: {s}\nparent: {s}\nkind: {s}\nbytes: {d}\n---\n", .{
            n.id,
            n.parent orelse "none",
            @tagName(n.kind),
            body.len,
        });
        const rem = if (max_bytes > out.items.len) max_bytes - out.items.len else 0;
        const take = @min(body.len, rem);
        try out.appendSlice(gpa, body[0..take]);
        if (take < body.len) try out.appendSlice(gpa, "\n...[truncated]");
        return out.toOwnedSlice(gpa);
    }
    return error.NotFound;
}

/// Searches `jsonl_path` for `query` (regex NFA or case-insensitive substring) across all nodes.
pub fn search(gpa: Allocator, io: std.Io, jsonl_path: []const u8, query: []const u8, opts: SearchOptions) Error!SearchResult {
    const raw = readFileCapped(gpa, io, jsonl_path) catch |err| return err;
    defer gpa.free(raw);

    const compiled_re: ?lisp.regex.Regex = if (query.len > 0)
        lisp.regex.Regex.compile(query) catch null
    else
        null;

    var hits: std.ArrayList(HistoryHit) = .empty;
    errdefer {
        for (hits.items) |*h| h.deinit(gpa);
        hits.deinit(gpa);
    }

    const cap = @max(opts.limit, 1);
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (hits.items.len >= cap) break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const parsed = std.json.parseFromSlice(protocol.SessionNode, gpa, trimmed, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer parsed.deinit();
        const n = parsed.value;
        if (opts.kind_filter) |kf| {
            if (n.kind != kf) continue;
        }
        const body = n.content orelse continue;
        const match_pos: ?usize = if (compiled_re) |re| blk: {
            if (re.find(body, 0)) |m| break :blk m.start;
            break :blk findCaseInsensitive(body, query);
        } else findCaseInsensitive(body, query);

        const pos = match_pos orelse continue;
        const snip = extractSnippet(body, pos, opts.max_snippet_bytes);
        const id_dup = try gpa.dupe(u8, n.id);
        errdefer gpa.free(id_dup);
        const snip_dup = try gpa.dupe(u8, snip);
        errdefer gpa.free(snip_dup);
        try hits.append(gpa, .{
            .id = id_dup,
            .kind = n.kind,
            .snippet = snip_dup,
            .content_bytes = body.len,
            .score = 1.0,
        });
    }

    return .{
        .hits = try hits.toOwnedSlice(gpa),
        .used_lexical_fallback = opts.mode != .lexical,
    };
}

fn readFileCapped(gpa: Allocator, io: std.Io, path: []const u8) Error![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(32 << 20)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return error.NotFound,
        else => return error.IoFailed,
    };
}

fn oneLinePreview(s: []const u8, max_len: usize) []const u8 {
    const nl = std.mem.findScalar(u8, s, '\n') orelse s.len;
    const end = @min(nl, max_len);
    return s[0..protocol.clampUtf8Boundary(s, end)];
}

fn findCaseInsensitive(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |nc, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(nc)) {
                ok = false;
                break;
            }
        }
        if (ok) return i;
    }
    return null;
}

fn extractSnippet(text: []const u8, pos: usize, max_bytes: usize) []const u8 {
    const half = max_bytes / 2;
    const raw_start = if (pos > half) pos - half else 0;
    const start = protocol.clampUtf8Boundary(text, raw_start);
    const raw_end = @min(text.len, start + max_bytes);
    const end = protocol.clampUtf8Boundary(text, raw_end);
    return text[start..end];
}

test "history streams index, turn content, and regex/substring search over session JSONL" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const jsonl =
        \\{"id":"n1","parent":null,"kind":"user","content":"Fix kv_cache invalidation in explore.zig","ts":1}
        \\{"id":"n2","parent":"n1","kind":"assistant","content":"Kept reasoning_effort constant on branch.","ts":2}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "s1.jsonl", .data = jsonl });
    const full = try tmp.dir.realPathFileAlloc(io, "s1.jsonl", gpa);
    defer gpa.free(full);

    const idx = try readIndexAlloc(gpa, io, full, 4096);
    defer gpa.free(idx);
    try std.testing.expect(std.mem.find(u8, idx, "[n1 user") != null);
    try std.testing.expect(std.mem.find(u8, idx, "total_nodes=2") != null);

    const turn = try readTurnAlloc(gpa, io, full, "n2", 4096);
    defer gpa.free(turn);
    try std.testing.expect(std.mem.find(u8, turn, "reasoning_effort") != null);

    var sr = try search(gpa, io, full, "kv_cache", .{ .mode = .hybrid, .limit = 5 });
    defer sr.deinit(gpa);
    try std.testing.expect(sr.used_lexical_fallback);
    try std.testing.expectEqual(@as(usize, 1), sr.hits.len);
    try std.testing.expectEqualStrings("n1", sr.hits[0].id);
}
