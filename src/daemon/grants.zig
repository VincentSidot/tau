//! RAM-only temporary read-only share grants for single-session review links.
//!
//! Each grant binds a random bearer token (`tau_share_<32 hex>`) to ONE session ID,
//! an expiration timestamp (`ttl_seconds`), and an optional frozen sequence watermark
//! (`max_seq`). Only `SHA-256(token)` is retained in RAM; all grants are wiped on
//! `POST /vault/lock` and daemon shutdown.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.grants);
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Maximum concurrent active grants held in RAM.
pub const max_grants: usize = 64;
/// Default share link lifetime (30 minutes).
pub const default_ttl_seconds: u64 = 1800;
/// Minimum allowed share link lifetime (30 seconds).
pub const min_ttl_seconds: u64 = 30;
/// Maximum allowed share link lifetime (24 hours).
pub const max_ttl_seconds: u64 = 86_400;

const GrantEntry = struct {
    id: [10]u8, // "g-" ++ 8 hex chars
    token_hash: [32]u8,
    session_id: []u8,
    label: []u8,
    created_ts: i64,
    expires_ts: i64,
    max_seq: ?u32,

    fn deinit(self: *GrantEntry, gpa: Allocator) void {
        std.crypto.secureZero(u8, &self.token_hash);
        gpa.free(self.session_id);
        gpa.free(self.label);
    }
};

/// Owned result of resolving a share token.
pub const ResolvedGrant = struct {
    session_id: []u8,
    max_seq: ?u32,
    expires_ts: i64,

    /// Frees the owned `session_id` string.
    pub fn deinit(self: *ResolvedGrant, gpa: Allocator) void {
        gpa.free(self.session_id);
    }
};

/// Arena-owned list of public grant descriptors returned by `GET /vault/grants`.
pub const OwnedGrantList = struct {
    arena: std.heap.ArenaAllocator,
    items: []protocol.vault.ShareGrantInfo,

    /// Releases all arena memory.
    pub fn deinit(self: *OwnedGrantList) void {
        self.arena.deinit();
    }
};

/// Owned creation result containing the one-time raw bearer token.
pub const CreatedGrant = struct {
    token: [42]u8, // "tau_share_" (10) + 32 hex chars
    id: [10]u8,
    created_ts: i64,
    expires_ts: i64,
    max_seq: ?u32,
};

/// Thread-safe, bounded, RAM-only table of active share grants.
pub const GrantStore = struct {
    mu: std.Io.Mutex = .init,
    entries: std.ArrayList(GrantEntry) = .empty,

    /// Releases all entries and wipes token hashes from memory.
    pub fn deinit(self: *GrantStore, gpa: Allocator) void {
        for (self.entries.items) |*e| e.deinit(gpa);
        self.entries.deinit(gpa);
    }

    /// Removes and wipes all active grants (called on `POST /vault/lock`).
    pub fn revokeAll(self: *GrantStore, gpa: Allocator, io: std.Io) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.entries.items) |*e| e.deinit(gpa);
        self.entries.clearRetainingCapacity();
    }

    /// Creates a new read-only share grant for `session_id` and returns its one-time token.
    pub fn create(
        self: *GrantStore,
        gpa: Allocator,
        io: std.Io,
        session_id: []const u8,
        ttl_seconds_opt: ?u64,
        max_seq: ?u32,
        label_opt: ?[]const u8,
    ) error{ OutOfMemory, TooManyGrants }!CreatedGrant {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        const now = nowSeconds(io);
        self.purgeExpiredLocked(gpa, now);
        if (self.entries.items.len >= max_grants) return error.TooManyGrants;

        const raw_ttl = ttl_seconds_opt orelse default_ttl_seconds;
        const ttl = std.math.clamp(raw_ttl, min_ttl_seconds, max_ttl_seconds);
        const expires_ts = now + @as(i64, @intCast(ttl));

        var id_rand: [4]u8 = undefined;
        io.random(&id_rand);
        var id_buf: [10]u8 = undefined;
        id_buf[0] = 'g';
        id_buf[1] = '-';
        hexLowerInto(id_buf[2..], &id_rand);

        var tok_rand: [16]u8 = undefined;
        defer std.crypto.secureZero(u8, &tok_rand);
        io.random(&tok_rand);
        var token_buf: [42]u8 = undefined;
        @memcpy(token_buf[0..10], "tau_share_");
        hexLowerInto(token_buf[10..], &tok_rand);

        var token_hash: [32]u8 = undefined;
        Sha256.hash(&token_buf, &token_hash, .{});

        const sid_copy = try gpa.dupe(u8, session_id);
        errdefer gpa.free(sid_copy);
        const lbl_copy = try gpa.dupe(u8, label_opt orelse "");
        errdefer gpa.free(lbl_copy);

        try self.entries.append(gpa, .{
            .id = id_buf,
            .token_hash = token_hash,
            .session_id = sid_copy,
            .label = lbl_copy,
            .created_ts = now,
            .expires_ts = expires_ts,
            .max_seq = max_seq,
        });

        return .{
            .token = token_buf,
            .id = id_buf,
            .created_ts = now,
            .expires_ts = expires_ts,
            .max_seq = max_seq,
        };
    }

    /// Validates `token` in constant time against non-expired grants and returns the bound session ID.
    pub fn resolve(self: *GrantStore, gpa: Allocator, io: std.Io, token: []const u8) Allocator.Error!?ResolvedGrant {
        if (!std.mem.startsWith(u8, token, "tau_share_") or token.len != 42) return null;
        var digest: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &digest);
        Sha256.hash(token, &digest, .{});

        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const now = nowSeconds(io);
        self.purgeExpiredLocked(gpa, now);

        for (self.entries.items) |e| {
            if (std.crypto.timing_safe.eql([32]u8, e.token_hash, digest)) {
                return .{
                    .session_id = try gpa.dupe(u8, e.session_id),
                    .max_seq = e.max_seq,
                    .expires_ts = e.expires_ts,
                };
            }
        }
        return null;
    }

    /// Lists non-expired grant metadata (never exposes tokens).
    pub fn list(self: *GrantStore, gpa: Allocator, io: std.Io) Allocator.Error!OwnedGrantList {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const now = nowSeconds(io);
        self.purgeExpiredLocked(gpa, now);

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const out = try a.alloc(protocol.vault.ShareGrantInfo, self.entries.items.len);
        for (self.entries.items, 0..) |e, i| {
            out[i] = .{
                .id = try a.dupe(u8, &e.id),
                .session_id = try a.dupe(u8, e.session_id),
                .label = try a.dupe(u8, e.label),
                .created_ts = e.created_ts,
                .expires_ts = e.expires_ts,
                .max_seq = e.max_seq,
            };
        }
        return .{ .arena = arena, .items = out };
    }

    /// Revokes grant `id`; returns `true` if found and removed.
    pub fn revoke(self: *GrantStore, gpa: Allocator, io: std.Io, id: []const u8) bool {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.entries.items, 0..) |*e, i| {
            if (std.mem.eql(u8, &e.id, id)) {
                e.deinit(gpa);
                _ = self.entries.swapRemove(i);
                return true;
            }
        }
        return false;
    }

    fn purgeExpiredLocked(self: *GrantStore, gpa: Allocator, now: i64) void {
        var i: usize = 0;
        while (i < self.entries.items.len) {
            if (self.entries.items[i].expires_ts <= now) {
                self.entries.items[i].deinit(gpa);
                _ = self.entries.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }
};

// ---- HTTP Route Handlers ---------------------------------------------------

/// Handles `POST /vault/grants`.
pub fn handleCreateGrant(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBodyLimited(d.gpa, req, 16 * 1024)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed = std.json.parseFromSlice(protocol.vault.CreateGrantRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    // Verify session exists and vault is unlocked (if encrypted).
    var refs = d.engine.store.loadRefs(parsed.value.session_id) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer refs.deinit();

    const max_seq: ?u32 = if (parsed.value.frozen)
        (if (refs.refs.next_seq > 0) refs.refs.next_seq - 1 else 0)
    else
        null;

    var created = d.grants.create(
        d.gpa,
        d.io,
        parsed.value.session_id,
        parsed.value.ttl_seconds,
        max_seq,
        parsed.value.label,
    ) catch |err| switch (err) {
        error.TooManyGrants => {
            try routes.respondError(d.gpa, req, .too_many_requests, "too many active share grants");
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer std.crypto.secureZero(u8, &created.token);

    const resp: protocol.vault.CreateGrantResponse = .{
        .token = &created.token,
        .grant = .{
            .id = &created.id,
            .session_id = parsed.value.session_id,
            .label = parsed.value.label orelse "",
            .created_ts = created.created_ts,
            .expires_ts = created.expires_ts,
            .max_seq = created.max_seq,
        },
    };
    try routes.respondJson(d.gpa, req, .created, resp);
}

/// Handles `GET /vault/grants`.
pub fn handleListGrants(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var listed = try d.grants.list(d.gpa, d.io);
    defer listed.deinit();
    try routes.respondJson(d.gpa, req, .ok, protocol.vault.GrantsListResponse{ .grants = listed.items });
}

/// Handles `DELETE /vault/grants/:id`.
pub fn handleRevokeGrant(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    id: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    if (!d.grants.revoke(d.gpa, d.io, id)) {
        try routes.respondError(d.gpa, req, .not_found, "grant not found");
        return;
    }
    try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
}

/// Returns `true` when `req` carries a share-grant token (`tau_share_...`) via
/// `Authorization`, `X-Share-Token`, or `?token=` query parameter (`#45`, `#48`, `#51`).
pub fn isShareGrantRequest(req: *const std.http.Server.Request, query: []const u8) bool {
    if (routes.queryParam(query, "token")) |tok| {
        if (std.mem.startsWith(u8, tok, "tau_share_")) return true;
    }
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization") or std.ascii.eqlIgnoreCase(h.name, "x-share-token")) {
            if (std.mem.find(u8, h.value, "tau_share_") != null) return true;
        }
    }
    return false;
}

/// Dispatches read-only `GET /share/:token` and `GET /share/:token/media/:filename`.
pub fn dispatchShare(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    path: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!bool {
    if (!std.mem.startsWith(u8, path, "/share/")) return false;
    const rest = path["/share/".len..];
    if (rest.len == 0) return false;

    if (std.mem.find(u8, rest, "/media/")) |idx| {
        const token = rest[0..idx];
        const filename = rest[idx + "/media/".len ..];
        if (token.len == 0 or filename.len == 0) return false;
        try handleShareMedia(d, req, token, filename);
        return true;
    }

    if (std.mem.findScalar(u8, rest, '/') != null) return false;
    try handleShareRead(d, req, rest, query);
    return true;
}

fn handleShareRead(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    token: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var resolved = (try d.grants.resolve(d.gpa, d.io, token)) orelse {
        try routes.respondError(d.gpa, req, .unauthorized, "share link invalid or expired");
        return;
    };
    defer resolved.deinit(d.gpa);

    var refs = d.engine.store.loadRefs(resolved.session_id) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer refs.deinit();

    var all = d.engine.store.loadAllNodes(resolved.session_id) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer all.deinit();

    var filtered: std.ArrayList(protocol.SessionNode) = .empty;
    defer filtered.deinit(d.gpa);
    for (all.nodes) |n| {
        if (resolved.max_seq) |cap| {
            if (parseNodeSeq(n.id)) |seq| {
                if (seq > cap) continue;
            }
        }
        var clean = n;
        // Never expose internal model-only notes, dictated spans, or resource snapshots on shared links (`#70.4`, `#85`, `#110`).
        clean.note = null;
        clean.dictated = null;
        clean.mcp_resources = null;
        try filtered.append(d.gpa, clean);
    }

    const nodes_view = filtered.items;
    const head_id = if (resolved.max_seq != null and nodes_view.len > 0)
        nodes_view[nodes_view.len - 1].id
    else
        refs.refs.head;

    const want_md = if (routes.queryParam(query, "format")) |fmt| std.mem.eql(u8, fmt, "md") else false;
    if (want_md) {
        var md: std.ArrayList(u8) = .empty;
        defer md.deinit(d.gpa);
        try renderMarkdownTranscript(d.gpa, &md, resolved.session_id, refs.refs, nodes_view, token, resolved.max_seq != null);
        const md_headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "text/markdown; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
        };
        req.respond(md.items, .{ .status = .ok, .extra_headers = &md_headers }) catch |err| {
            log.debug("share markdown respond failed: {t}", .{err});
        };
        return;
    }

    const detail: protocol.SessionDetailResponse = .{
        .summary = .{
            .id = resolved.session_id,
            .cwd = refs.refs.cwd,
            .model = refs.refs.model,
            .head = head_id,
            .branch = refs.refs.active_branch,
            .node_count = @intCast(nodes_view.len),
            .created_ts = refs.refs.created_ts,
            .private = protocol.isPrivateSessionId(resolved.session_id),
            .encrypted = d.engine.store.isSessionEncrypted(resolved.session_id),
        },
        .nodes = nodes_view,
    };
    try routes.respondJson(d.gpa, req, .ok, detail);
}

fn handleShareMedia(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    token: []const u8,
    filename: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var resolved = (try d.grants.resolve(d.gpa, d.io, token)) orelse {
        try routes.respondError(d.gpa, req, .unauthorized, "share link invalid or expired");
        return;
    };
    defer resolved.deinit(d.gpa);

    const bytes = d.engine.store.readMedia(d.gpa, resolved.session_id, filename) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer d.gpa.free(bytes);

    const mime = store.media.mimeFromFilename(filename);
    const hdrs = [_]std.http.Header{
        .{ .name = "content-type", .value = mime },
        .{ .name = "cache-control", .value = "no-store" },
    };
    req.respond(bytes, .{ .status = .ok, .extra_headers = &hdrs }) catch |err| {
        log.debug("share media respond failed: {t}", .{err});
    };
}

fn renderMarkdownTranscript(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    sid: []const u8,
    refs: protocol.SessionRefs,
    nodes: []const protocol.SessionNode,
    token: []const u8,
    frozen: bool,
) Allocator.Error!void {
    try out.print(gpa, "# Shared Session `{s}`\n\n- **Model**: `{s}`\n- **Mode**: {s}\n- **Nodes**: {d}\n\n---\n\n", .{
        sid,
        refs.model,
        if (frozen) "frozen snapshot" else "live (expires on TTL)",
        nodes.len,
    });
    for (nodes) |n| {
        switch (n.kind) {
            .meta, .heard => continue,
            .system => {
                try out.appendSlice(gpa, "## System\n\n");
                if (n.content) |c| try out.appendSlice(gpa, c);
                try out.appendSlice(gpa, "\n\n");
            },
            .user => {
                try out.print(gpa, "## User (`{s}`)\n\n", .{n.id});
                if (n.content) |c| try out.appendSlice(gpa, c);
                for (n.images) |img| {
                    if (std.mem.startsWith(u8, img, "media:")) {
                        try out.print(gpa, "\n\n![attachment](/s/{s}/media/{s})", .{ token, img["media:".len..] });
                    }
                }
                try out.appendSlice(gpa, "\n\n");
            },
            .assistant => {
                try out.print(gpa, "## Assistant (`{s}`)\n\n", .{n.id});
                if (n.reasoning) |r| {
                    if (r.len > 0) try out.print(gpa, "<details><summary>Reasoning</summary>\n\n{s}\n\n</details>\n\n", .{r});
                }
                if (n.content) |c| {
                    if (c.len > 0) try out.print(gpa, "{s}\n\n", .{c});
                }
                for (n.tool_calls) |tc| {
                    try out.print(gpa, "- Tool call `{s}`: `{s}`\n", .{ tc.name, tc.arguments });
                }
                if (n.tool_calls.len > 0) try out.append(gpa, '\n');
            },
            .tool => {
                try out.print(gpa, "### Tool Result `{s}` (exit={d})\n\n```\n", .{
                    n.tool_name orelse "tool",
                    n.exit_code orelse 0,
                });
                if (n.content) |c| try out.appendSlice(gpa, c);
                try out.appendSlice(gpa, "\n```\n\n");
            },
            .compact => {
                try out.print(gpa, "## Compact Summary (`{s}`)\n\n", .{n.id});
                if (n.content) |c| try out.appendSlice(gpa, c);
                try out.appendSlice(gpa, "\n\n");
            },
        }
    }
}

fn parseNodeSeq(node_id: []const u8) ?u32 {
    if (node_id.len < 2 or node_id[0] != 'n') return null;
    return std.fmt.parseInt(u32, node_id[1..], 10) catch null;
}

fn nowSeconds(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

fn hexLowerInto(dst: []u8, src: []const u8) void {
    const alphabet = "0123456789abcdef";
    for (src, 0..) |b, i| {
        dst[i * 2] = alphabet[b >> 4];
        dst[i * 2 + 1] = alphabet[b & 0x0f];
    }
}
