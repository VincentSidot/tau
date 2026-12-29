//! In-RAM `/void/` virtual filesystem & `/proc`-style multi-agent workspace (`#20`).
//! Provides `/void/manual/*`, `/void/self/*`, `/void/agents/<id>/*`, `/void/groups/<gid>/*`,
//! refcounted zero-copy `MediaStore`, staleness-aware `ValueStore`, streaming `history/`,
//! atomic CAS `edit`/`append`, in-RAM regex `grep`, and strict per-session RAM quotas.

const std = @import("std");
const protocol = @import("protocol");
const lisp = @import("lisp");

/// Refcounted in-RAM media store for first-class multimodal `ImageRef` blobs.
pub const media = @import("media.zig");
/// Static compiled progressive-disclosure manuals (`/void/manual/*`).
pub const manual = @import("manual.zig");
/// Staleness-aware per-agent `ValueStore` (`def`, `defn!`, `*1..*3`).
pub const store = @import("store.zig");
/// Streaming JSONL history reader (`/void/self/history/*`).
pub const history = @import("history.zig");
/// In-RAM file buckets, signed message logs, line slicing, and grep helpers.
pub const bucket = @import("bucket.zig");
/// Read-only `/void/scripts/` loader, `/void promote`, and `VoidStats` telemetry (`#24`).
pub const scripts = @import("scripts.zig");
/// Aggregated RAM & binding telemetry for a session's `VoidFS`.
pub const VoidStats = scripts.VoidStats;

/// Per-agent and per-group RAM workspace containers (`AgentSpace`, `GroupSpace`).
pub const spaces = @import("spaces.zig");
/// Shared `VoidFS` <-> `lisp` host-bridge helpers reused by `core` and `apps/tau-lang`.
pub const bridge = @import("bridge.zig");

const Allocator = std.mem.Allocator;
const SignedMsg = bucket.SignedMsg;

/// Default per-agent `/void/self/scratch/` quota (4 MiB).
pub const default_scratch_bytes = spaces.default_scratch_bytes;
/// Default per-group `/void/groups/<gid>/shared/` quota (8 MiB).
pub const default_group_bytes = spaces.default_group_bytes;
/// Default maximum files per bucket.
pub const default_max_files = spaces.default_max_files;
/// Default maximum single file size (512 KiB).
pub const default_max_file_bytes = spaces.default_max_file_bytes;
/// Default maximum messages retained per inbox or group board.
pub const default_max_messages: usize = 256;

/// Errors returned by `VoidFS` operations.
pub const Error = error{
    OutOfMemory,
    InvalidPath,
    NotFound,
    ReadOnly,
    AccessDenied,
    QuotaExceeded,
    OldTextNotFound,
    OldTextAmbiguous,
    InvalidPattern,
    IoFailed,
};

/// Returns true if `raw_path` targets the `/void/` namespace (absolute or alias).
pub const isVoidPath = bucket.isVoidPath;
/// Normalizes an absolute `/void/...` or short alias (`scratch/...`, `@id/...`, `#gid/...`).
pub const normalizePath = bucket.normalizePath;

/// Per-agent RAM workspace inside `VoidFS`.
pub const AgentSpace = spaces.AgentSpace;
/// Shared multi-agent workspace mounted at `/void/groups/<gid>/`.
pub const GroupSpace = spaces.GroupSpace;

/// Result returned by `edit` / `write` indicating the updated revision.
pub const WriteOutcome = bucket.WriteOutcome;

/// Thread-safe session-scoped `/void/` RAM virtual filesystem.
pub const VoidFS = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    session_jsonl_path: ?[]u8 = null,
    project_cwd: ?[]u8 = null,
    global_config_dir: ?[]u8 = null,
    agents: std.ArrayList(AgentSpace) = .empty,
    groups: std.ArrayList(GroupSpace) = .empty,
    media_store: media.MediaStore,

    /// Initializes a `VoidFS` instance with an optional backing session JSONL path for `history/`.
    pub fn init(gpa: Allocator, io: std.Io, session_jsonl_path: ?[]const u8) Allocator.Error!VoidFS {
        const jpath = if (session_jsonl_path) |p| try gpa.dupe(u8, p) else null;
        errdefer if (jpath) |p| gpa.free(p);
        var vfs: VoidFS = .{
            .gpa = gpa,
            .io = io,
            .session_jsonl_path = jpath,
            .media_store = media.MediaStore.init(gpa, media.default_max_media_bytes, media.default_max_blob_bytes),
        };
        errdefer vfs.deinit();
        try vfs.ensureAgent("main");
        return vfs;
    }

    /// Releases all agents, groups, value stores, and media blobs.
    pub fn deinit(self: *VoidFS) void {
        if (self.session_jsonl_path) |p| self.gpa.free(p);
        if (self.project_cwd) |p| self.gpa.free(p);
        if (self.global_config_dir) |p| self.gpa.free(p);
        for (self.agents.items) |*a| a.deinit(self.gpa);
        self.agents.deinit(self.gpa);
        for (self.groups.items) |*g| g.deinit(self.gpa);
        self.groups.deinit(self.gpa);
        self.media_store.deinit();
    }

    /// Configures `<project_cwd>/.tau/scripts` and `<global_config_dir>/scripts` for `/void/scripts/`.
    pub fn setScriptDirs(self: *VoidFS, project_cwd: ?[]const u8, global_config_dir: ?[]const u8) Allocator.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (project_cwd) |p| {
            const dup = try self.gpa.dupe(u8, p);
            if (self.project_cwd) |old| self.gpa.free(old);
            self.project_cwd = dup;
        }
        if (global_config_dir) |g| {
            const dup = try self.gpa.dupe(u8, g);
            if (self.global_config_dir) |old| self.gpa.free(old);
            self.global_config_dir = dup;
        }
    }

    /// Returns a thread-safe `VoidStats` telemetry snapshot for `/usage` and `/void`.
    pub fn statsSnapshot(self: *VoidFS, caller_id: []const u8, now_ms: i64) VoidStats {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var st: VoidStats = .{
            .media_blobs = @intCast(self.media_store.entries.items.len),
            .media_bytes = self.media_store.total_blob_bytes,
            .agent_count = @intCast(self.agents.items.len),
            .group_count = @intCast(self.groups.items.len),
        };
        if (self.findAgentLocked(caller_id)) |idx| {
            const a = &self.agents.items[idx];
            st.scratch_files = @intCast(a.scratch.files.items.len);
            st.scratch_bytes = a.scratch.total_bytes;
            st.value_bindings = @intCast(a.values.entries.items.len);
            st.value_bytes = a.values.total_bytes;
            for (a.values.entries.items) |e| {
                if (a.values.get(e.name, now_ms)) |hit| {
                    if (hit.meta.freshness != .fresh) st.stale_bindings += 1;
                }
            }
        }
        return st;
    }

    /// Promotes a `/void/self/scratch/<rel>` script into `<project_cwd>/.tau/scripts/<target_name>.clj`.
    pub fn promoteScratch(self: *VoidFS, caller_id: []const u8, scratch_path: []const u8, target_name: []const u8) Error![]u8 {
        const content = try self.readAlloc(caller_id, scratch_path, null, null, 0);
        defer self.gpa.free(content);
        self.mu.lockUncancelable(self.io);
        const cwd_opt = if (self.project_cwd) |p| self.gpa.dupe(u8, p) catch null else null;
        self.mu.unlock(self.io);
        const cwd = cwd_opt orelse return error.NotFound;
        defer self.gpa.free(cwd);
        return scripts.promoteScriptAlloc(self.gpa, self.io, cwd, target_name, content) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidPath => error.InvalidPath,
            error.IoFailed => error.IoFailed,
        };
    }

    /// Ensures an `AgentSpace` exists for `agent_id`.
    pub fn ensureAgent(self: *VoidFS, agent_id: []const u8) Allocator.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.findAgentLocked(agent_id) != null) return;
        try self.agents.append(self.gpa, try AgentSpace.init(self.gpa, agent_id));
    }

    /// Creates a child agent with CoW-cloned `ValueStore` and zero-copy `MediaStore` refs from `parent_id`.
    pub fn forkAgentCow(self: *VoidFS, parent_id: []const u8, child_id: []const u8) Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.findAgentLocked(child_id) != null) return;
        var child = try AgentSpace.init(self.gpa, child_id);
        errdefer child.deinit(self.gpa);

        if (self.findAgentLocked(parent_id)) |pidx| {
            child.values.deinit();
            child.values = self.agents.items[pidx].values.cloneForFork(self.gpa) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.QuotaExceeded => return error.QuotaExceeded,
                error.NotPersistable => return error.IoFailed,
            };
        }
        try self.agents.append(self.gpa, child);

        const src_pre = try self.gpa.print("/void/agents/{s}/media/", .{parent_id});
        defer self.gpa.free(src_pre);
        const dst_pre = try self.gpa.print("/void/agents/{s}/media/", .{child_id});
        defer self.gpa.free(dst_pre);
        _ = self.media_store.clonePrefixCow(src_pre, dst_pre) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.QuotaExceeded => return error.QuotaExceeded,
            error.InvalidPath => return error.InvalidPath,
            error.NotFound => return error.NotFound,
        };
    }

    /// Creates a shared multi-agent group workspace at `/void/groups/<group_id>/`.
    pub fn createGroup(self: *VoidFS, group_id: []const u8, owner_id: []const u8) Error!void {
        if (group_id.len == 0 or group_id.len > 48) return error.InvalidPath;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.findGroupLocked(group_id) != null) return;
        try self.groups.append(self.gpa, try GroupSpace.init(self.gpa, group_id, owner_id));
    }

    /// Adds `agent_id` as a member of `group_id`.
    pub fn addGroupMember(self: *VoidFS, group_id: []const u8, agent_id: []const u8) Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const gidx = self.findGroupLocked(group_id) orelse return error.NotFound;
        if (self.groups.items[gidx].isMember(agent_id)) return;
        try self.groups.items[gidx].members.append(self.gpa, try self.gpa.dupe(u8, agent_id));
    }

    /// Updates `/void/self/status`, `/void/self/permissions`, `/void/self/loop`, or `/void/self/cron`.
    pub fn setAgentStatus(self: *VoidFS, agent_id: []const u8, status_text: []const u8) Allocator.Error!void {
        try self.setAgentSynthText(agent_id, .status, status_text);
    }

    /// Updates `/void/self/permissions`.
    pub fn setAgentPermissions(self: *VoidFS, agent_id: []const u8, perm_text: []const u8) Allocator.Error!void {
        try self.setAgentSynthText(agent_id, .permissions, perm_text);
    }

    /// Updates `/void/self/loop` or `/void/self/cron` synthetic view for `agent_id`.
    pub fn setAgentAutonomyView(self: *VoidFS, agent_id: []const u8, is_cron: bool, text: []const u8) Allocator.Error!void {
        try self.setAgentSynthText(agent_id, if (is_cron) .cron else .loop, text);
    }

    /// Updates `/void/self/compaction` synthetic view for `agent_id` (`#36`).
    pub fn setAgentCompactionView(self: *VoidFS, agent_id: []const u8, text: []const u8) Allocator.Error!void {
        try self.setAgentSynthText(agent_id, .compaction, text);
    }

    fn setAgentSynthText(self: *VoidFS, agent_id: []const u8, field: enum { status, permissions, compaction, loop, cron }, text: []const u8) Allocator.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const idx = self.findAgentLocked(agent_id) orelse return;
        const dup = try self.gpa.dupe(u8, text);
        const slot = switch (field) {
            .status => &self.agents.items[idx].status_text,
            .permissions => &self.agents.items[idx].permissions_text,
            .compaction => &self.agents.items[idx].compaction_text,
            .loop => &self.agents.items[idx].loop_text,
            .cron => &self.agents.items[idx].cron_text,
        };
        self.gpa.free(slot.*);
        slot.* = dup;
    }

    /// Propagates host-file modification staleness across all agents' `ValueStore`s.
    pub fn notifyFileModified(self: *VoidFS, path: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.agents.items) |*ag| ag.values.markFileModified(path);
    }

    /// Marks `:bash` bindings `MAYBE_STALE` across all agents after a shell command succeeds.
    pub fn notifyPostBash(self: *VoidFS) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.agents.items) |*ag| ag.values.markPostBash();
    }

    /// Marks `:mcp` bindings from `server` `MAYBE_STALE` across all agents.
    pub fn notifyMcpServerCalled(self: *VoidFS, server: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.agents.items) |*ag| ag.values.markMcpServerCalled(server);
    }

    /// Stores a binding into `agent_id`'s `ValueStore`.
    pub fn putAgentValue(
        self: *VoidFS,
        agent_id: []const u8,
        name: []const u8,
        value: lisp.Value,
        turn: u32,
        now_ms: i64,
        ttl_ms: ?u64,
        provenance: store.Provenance,
    ) store.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const idx = self.findAgentLocked(agent_id) orelse return;
        try self.agents.items[idx].values.put(name, value, turn, now_ms, ttl_ms, provenance);
    }

    /// Shifts `*1..*3` history in `agent_id`'s `ValueStore`.
    pub fn pushAgentHistory(
        self: *VoidFS,
        agent_id: []const u8,
        value: lisp.Value,
        turn: u32,
        now_ms: i64,
        provenance: store.Provenance,
    ) store.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const idx = self.findAgentLocked(agent_id) orelse return;
        try self.agents.items[idx].values.pushHistory(value, turn, now_ms, provenance);
    }

    /// Clones a stored value from `agent_id`'s `ValueStore` into `dst_aa` along with its freshness metadata.
    pub fn getAgentValueClone(
        self: *VoidFS,
        dst_aa: Allocator,
        agent_id: []const u8,
        name: []const u8,
        now_ms: i64,
    ) Allocator.Error!?struct { value: lisp.Value, meta: store.BindingMeta } {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const idx = self.findAgentLocked(agent_id) orelse return null;
        const hit = self.agents.items[idx].values.get(name, now_ms) orelse return null;
        const cloned = lisp.value.deepClone(dst_aa, hit.value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotPersistable => return null,
        };
        var meta = hit.meta;
        meta.name = try dst_aa.dupe(u8, hit.meta.name);
        meta.stale_reason = try dst_aa.dupe(u8, hit.meta.stale_reason);
        return .{ .value = cloned, .meta = meta };
    }

    /// Owned result of draining an agent's inbox with optional separated model note and dictated spans (`#70`, `#85`).
    pub const DrainedInbox = struct {
        text: []u8,
        note: ?[]u8 = null,
        dictated: ?[]protocol.DictatedSpan = null,

        /// Releases owned text, optional note, and optional dictated spans.
        pub fn deinit(self: *DrainedInbox, gpa: Allocator) void {
            gpa.free(self.text);
            if (self.note) |n| gpa.free(n);
            if (self.dictated) |d| gpa.free(d);
        }
    };

    /// Queues a signed message (plus optional model-only `note`) directly into `agent_id`'s inbox (`#70`).
    pub fn pushAgentInboxWithNote(
        self: *VoidFS,
        agent_id: []const u8,
        from: []const u8,
        text: []const u8,
        note_opt: ?[]const u8,
    ) Allocator.Error!void {
        return self.pushAgentInboxFull(agent_id, from, text, note_opt, null);
    }

    /// Queues a signed message with optional model-only `note` and `dictated` spans (`#70`, `#85`).
    pub fn pushAgentInboxFull(
        self: *VoidFS,
        agent_id: []const u8,
        from: []const u8,
        text: []const u8,
        note_opt: ?[]const u8,
        dictated_opt: ?[]const protocol.DictatedSpan,
    ) Allocator.Error!void {
        try self.ensureAgent(agent_id);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const idx = self.findAgentLocked(agent_id) orelse return;
        var ag = &self.agents.items[idx];
        const from_dup = try self.gpa.dupe(u8, from);
        errdefer self.gpa.free(from_dup);
        const text_dup = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(text_dup);
        const trimmed_note = if (note_opt) |n| std.mem.trim(u8, n, " \t\r\n") else "";
        const note_dup: ?[]u8 = if (trimmed_note.len > 0) try self.gpa.dupe(u8, trimmed_note) else null;
        errdefer if (note_dup) |n| self.gpa.free(n);
        const dict_dup: ?[]protocol.DictatedSpan = if (dictated_opt) |ds|
            (if (ds.len > 0) try self.gpa.dupe(protocol.DictatedSpan, ds) else null)
        else
            null;
        errdefer if (dict_dup) |d| self.gpa.free(d);
        if (ag.inbox.items.len >= default_max_messages) {
            var old = ag.inbox.orderedRemove(0);
            old.deinit(self.gpa);
        }
        const seq = ag.next_inbox_seq;
        ag.next_inbox_seq += 1;
        try ag.inbox.append(self.gpa, .{ .seq = seq, .from = from_dup, .text = text_dup, .note = note_dup, .dictated = dict_dup });
    }

    /// Drains and clears all unread inbox messages for `agent_id`, keeping user text, optional
    /// model notes, and shifted `dictated` spans cleanly apart (`#70`, `#85`).
    pub fn drainAgentInboxWithNote(self: *VoidFS, gpa: Allocator, agent_id: []const u8) Allocator.Error!DrainedInbox {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const idx = self.findAgentLocked(agent_id) orelse return .{ .text = try gpa.dupe(u8, ""), .note = null, .dictated = null };
        var ag = &self.agents.items[idx];
        if (ag.inbox.items.len == 0) return .{ .text = try gpa.dupe(u8, ""), .note = null, .dictated = null };
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var notes: std.ArrayList(u8) = .empty;
        errdefer notes.deinit(gpa);
        var spans: std.ArrayList(protocol.DictatedSpan) = .empty;
        errdefer spans.deinit(gpa);
        for (ag.inbox.items, 0..) |*m, i| {
            if (i > 0) try out.append(gpa, '\n');
            const base_off = out.items.len;
            try out.appendSlice(gpa, m.text);
            if (m.dictated) |ds| {
                for (ds) |sp| {
                    try spans.append(gpa, .{ .start = base_off + sp.start, .end = base_off + sp.end });
                }
            }
            if (m.note) |n| {
                if (n.len > 0) {
                    if (notes.items.len > 0) try notes.append(gpa, '\n');
                    try notes.appendSlice(gpa, n);
                }
            }
            m.deinit(self.gpa);
        }
        ag.inbox.clearRetainingCapacity();
        const text_owned = try out.toOwnedSlice(gpa);
        errdefer gpa.free(text_owned);
        const note_owned: ?[]u8 = if (notes.items.len > 0) try notes.toOwnedSlice(gpa) else blk: {
            notes.deinit(gpa);
            break :blk null;
        };
        errdefer if (note_owned) |no| gpa.free(no);
        const dict_owned: ?[]protocol.DictatedSpan = if (spans.items.len > 0) try spans.toOwnedSlice(gpa) else blk: {
            spans.deinit(gpa);
            break :blk null;
        };
        return .{ .text = text_owned, .note = note_owned, .dictated = dict_owned };
    }

    /// Drains and clears all unread inbox messages for `agent_id`, returning them newline-joined.
    /// Returns an empty slice when the inbox is empty.
    pub fn drainAgentInbox(self: *VoidFS, gpa: Allocator, agent_id: []const u8) Allocator.Error![]u8 {
        const res = try self.drainAgentInboxWithNote(gpa, agent_id);
        if (res.note) |n| gpa.free(n);
        if (res.dictated) |d| gpa.free(d);
        return res.text;
    }

    /// Removes `name` from `agent_id`'s `ValueStore`.
    pub fn removeAgentValue(self: *VoidFS, agent_id: []const u8, name: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const idx = self.findAgentLocked(agent_id) orelse return;
        _ = self.agents.items[idx].values.remove(name);
    }

    /// Stores image bytes in `/void/agents/<agent_id>/media/<name>` and returns an `ImageRef` cloned into `dst_aa`.
    pub fn storeAgentMedia(
        self: *VoidFS,
        dst_aa: Allocator,
        agent_id: []const u8,
        filename: []const u8,
        mime_opt: ?[]const u8,
        data: []const u8,
    ) media.Error!lisp.ImageRef {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const path = try self.gpa.print("/void/agents/{s}/media/{s}", .{ agent_id, filename });
        defer self.gpa.free(path);
        const ref = try self.media_store.putBytes(path, mime_opt, data);
        return .{
            .id = try dst_aa.dupe(u8, ref.id),
            .path = try dst_aa.dupe(u8, ref.path),
            .mime = try dst_aa.dupe(u8, ref.mime),
            .width = ref.width,
            .height = ref.height,
            .bytes = ref.bytes,
        };
    }

    /// Returns a copy of the binary payload and mime type for a stored media path (caller frees both).
    pub fn copyMediaBytes(self: *VoidFS, gpa: Allocator, path: []const u8) Allocator.Error!?struct { mime: []u8, data: []u8 } {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const blob = self.media_store.get(path) orelse return null;
        const mime = try gpa.dupe(u8, blob.mime);
        errdefer gpa.free(mime);
        const data = try gpa.dupe(u8, blob.data);
        return .{ .mime = mime, .data = data };
    }

    /// Shares an existing media blob zero-copy to `dst_path` and returns a cloned `ImageRef`.
    pub fn shareMediaPath(self: *VoidFS, dst_aa: Allocator, src_path: []const u8, dst_path: []const u8) media.Error!lisp.ImageRef {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const ref = try self.media_store.sharePath(src_path, dst_path);
        return .{
            .id = try dst_aa.dupe(u8, ref.id),
            .path = try dst_aa.dupe(u8, ref.path),
            .mime = try dst_aa.dupe(u8, ref.mime),
            .width = ref.width,
            .height = ref.height,
            .bytes = ref.bytes,
        };
    }

    /// Reads any `/void/*` path (with optional 1-based line slicing) on behalf of `caller_id`.
    pub fn readAlloc(
        self: *VoidFS,
        caller_id: []const u8,
        raw_path: []const u8,
        start_line: ?usize,
        end_line: ?usize,
        now_ms: i64,
    ) Error![]u8 {
        const norm = try normalizePath(self.gpa, raw_path);
        defer self.gpa.free(norm);

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const content = try self.readNormalizedLocked(caller_id, norm, now_ms);
        if (start_line == null and end_line == null) return content;
        defer self.gpa.free(content);
        return try bucket.sliceLines(self.gpa, content, start_line orelse 1, end_line);
    }

    /// Creates, overwrites (`old_text == ""`), patches, or appends to a writable `/void/*` path.
    pub fn editAlloc(
        self: *VoidFS,
        caller_id: []const u8,
        raw_path: []const u8,
        old_text: []const u8,
        new_text: []const u8,
    ) Error!WriteOutcome {
        const norm = try normalizePath(self.gpa, raw_path);
        errdefer self.gpa.free(norm);

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        // /void/self/scratch/<file>
        if (std.mem.startsWith(u8, norm, "/void/self/scratch/")) {
            const rel = norm["/void/self/scratch/".len..];
            const aidx = self.findAgentLocked(caller_id) orelse return error.NotFound;
            const rev = if (old_text.len == 0)
                try self.agents.items[aidx].scratch.writeOrReplace(self.gpa, rel, new_text)
            else
                try self.agents.items[aidx].scratch.patchExact(self.gpa, rel, old_text, new_text);
            self.agents.items[aidx].values.markVoidModified(norm, rev);
            return .{ .normalized_path = norm, .rev = rev, .bytes = new_text.len };
        }

        // /void/agents/<target>/inbox (WO append-only signed from=caller_id)
        if (std.mem.startsWith(u8, norm, "/void/agents/")) {
            const tail = norm["/void/agents/".len..];
            if (std.mem.endsWith(u8, tail, "/inbox")) {
                const target_id = tail[0 .. tail.len - "/inbox".len];
                if (old_text.len != 0) return error.ReadOnly;
                const tidx = self.findAgentLocked(target_id) orelse return error.NotFound;
                const seq = try self.appendSignedMsg(&self.agents.items[tidx].inbox, &self.agents.items[tidx].next_inbox_seq, caller_id, new_text);
                return .{ .normalized_path = norm, .rev = seq, .bytes = new_text.len };
            }
            return error.ReadOnly;
        }

        // /void/groups/<gid>/board or /void/groups/<gid>/shared/<file>
        if (std.mem.startsWith(u8, norm, "/void/groups/")) {
            const tail = norm["/void/groups/".len..];
            const slash = std.mem.findScalar(u8, tail, '/') orelse return error.ReadOnly;
            const gid = tail[0..slash];
            const sub = tail[slash + 1 ..];
            const gidx = self.findGroupLocked(gid) orelse return error.NotFound;
            if (!self.groups.items[gidx].isMember(caller_id)) return error.AccessDenied;

            if (std.mem.eql(u8, sub, "board")) {
                if (old_text.len != 0) return error.ReadOnly;
                const seq = try self.appendSignedMsg(&self.groups.items[gidx].board, &self.groups.items[gidx].next_board_seq, caller_id, new_text);
                return .{ .normalized_path = norm, .rev = seq, .bytes = new_text.len };
            }
            if (std.mem.startsWith(u8, sub, "shared/")) {
                const rel = sub["shared/".len..];
                const rev = if (old_text.len == 0)
                    try self.groups.items[gidx].shared.writeOrReplace(self.gpa, rel, new_text)
                else
                    try self.groups.items[gidx].shared.patchExact(self.gpa, rel, old_text, new_text);
                // Notify all agents' ValueStores that depended on this shared file.
                for (self.agents.items) |*ag| ag.values.markVoidModified(norm, rev);
                return .{ .normalized_path = norm, .rev = rev, .bytes = new_text.len };
            }
            return error.ReadOnly;
        }

        return error.ReadOnly;
    }

    /// Removes a file from `/void/self/scratch/` or `/void/groups/<gid>/shared/`.
    pub fn remove(self: *VoidFS, caller_id: []const u8, raw_path: []const u8) Error!bool {
        const norm = try normalizePath(self.gpa, raw_path);
        defer self.gpa.free(norm);

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        if (std.mem.startsWith(u8, norm, "/void/self/scratch/")) {
            const rel = norm["/void/self/scratch/".len..];
            const aidx = self.findAgentLocked(caller_id) orelse return error.NotFound;
            return self.agents.items[aidx].scratch.remove(self.gpa, rel);
        }
        if (std.mem.startsWith(u8, norm, "/void/groups/")) {
            const tail = norm["/void/groups/".len..];
            const slash = std.mem.findScalar(u8, tail, '/') orelse return error.ReadOnly;
            const gid = tail[0..slash];
            const sub = tail[slash + 1 ..];
            if (!std.mem.startsWith(u8, sub, "shared/")) return error.ReadOnly;
            const gidx = self.findGroupLocked(gid) orelse return error.NotFound;
            if (!self.groups.items[gidx].isMember(caller_id)) return error.AccessDenied;
            return self.groups.items[gidx].shared.remove(self.gpa, sub["shared/".len..]);
        }
        return error.ReadOnly;
    }

    /// Searches in-RAM `/void/` files matching `prefix_raw` using linear NFA regex `pattern`.
    pub fn grepAlloc(
        self: *VoidFS,
        caller_id: []const u8,
        pattern: []const u8,
        prefix_raw: []const u8,
        max_hits: usize,
    ) Error![]u8 {
        const re = lisp.regex.Regex.compile(pattern) catch return error.InvalidPattern;
        const norm_pre = try normalizePath(self.gpa, prefix_raw);
        defer self.gpa.free(norm_pre);

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        var hits: usize = 0;

        if (self.findAgentLocked(caller_id)) |aidx| {
            if (std.mem.startsWith(u8, "/void/self/scratch", norm_pre) or std.mem.startsWith(u8, norm_pre, "/void/self/scratch")) {
                try bucket.grepBucket(self.gpa, &re, "/void/self/scratch", &self.agents.items[aidx].scratch, &out, &hits, max_hits);
            }
        }
        for (self.groups.items) |*g| {
            if (!g.isMember(caller_id)) continue;
            const gpre = try self.gpa.print("/void/groups/{s}/shared", .{g.id});
            defer self.gpa.free(gpre);
            if (std.mem.startsWith(u8, gpre, norm_pre) or std.mem.startsWith(u8, norm_pre, gpre)) {
                try bucket.grepBucket(self.gpa, &re, gpre, &g.shared, &out, &hits, max_hits);
            }
        }
        return out.toOwnedSlice(self.gpa);
    }

    fn readNormalizedLocked(self: *VoidFS, caller_id: []const u8, norm: []const u8, now_ms: i64) Error![]u8 {
        if (std.mem.eql(u8, norm, "/void")) {
            return try self.formatRootSummaryLocked(caller_id);
        }
        if (std.mem.eql(u8, norm, "/void/manual")) {
            return try self.gpa.dupe(u8, manual.readTopic("index") orelse "");
        }
        if (std.mem.startsWith(u8, norm, "/void/manual/")) {
            const topic = norm["/void/manual/".len..];
            const text = manual.readTopic(topic) orelse return error.NotFound;
            return try self.gpa.dupe(u8, text);
        }
        if (std.mem.eql(u8, norm, "/void/scripts")) {
            return try scripts.listScriptsAlloc(self.gpa, self.io, self.global_config_dir, self.project_cwd);
        }
        if (std.mem.startsWith(u8, norm, "/void/scripts/")) {
            const rel = norm["/void/scripts/".len..];
            return scripts.readScriptAlloc(self.gpa, self.io, self.global_config_dir, self.project_cwd, rel) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidPath => error.InvalidPath,
                error.NotFound => error.NotFound,
            };
        }
        if (std.mem.startsWith(u8, norm, "/void/self")) {
            const sub = if (norm.len == "/void/self".len) "" else norm["/void/self/".len..];
            return try self.readAgentSpaceLocked(caller_id, caller_id, sub, true, now_ms);
        }
        if (std.mem.eql(u8, norm, "/void/agents")) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.gpa);
            for (self.agents.items) |a| {
                const first_nl = std.mem.findScalar(u8, a.status_text, '\n') orelse a.status_text.len;
                try out.print(self.gpa, "{s}  scratch={d}B  vars={d}  {s}\n", .{
                    a.id,
                    a.scratch.total_bytes,
                    a.values.entries.items.len,
                    a.status_text[0..first_nl],
                });
            }
            return out.toOwnedSlice(self.gpa);
        }
        if (std.mem.startsWith(u8, norm, "/void/agents/")) {
            const tail = norm["/void/agents/".len..];
            const slash = std.mem.findScalar(u8, tail, '/');
            const target_id = if (slash) |s| tail[0..s] else tail;
            const sub = if (slash) |s| tail[s + 1 ..] else "";
            return try self.readAgentSpaceLocked(caller_id, target_id, sub, std.mem.eql(u8, caller_id, target_id), now_ms);
        }
        if (std.mem.eql(u8, norm, "/void/groups")) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.gpa);
            for (self.groups.items) |g| {
                try out.print(self.gpa, "{s}  owner={s}  members={d}  posts={d}  shared={d}B\n", .{
                    g.id,
                    g.owner,
                    g.members.items.len,
                    g.board.items.len,
                    g.shared.total_bytes,
                });
            }
            return out.toOwnedSlice(self.gpa);
        }
        if (std.mem.startsWith(u8, norm, "/void/groups/")) {
            const tail = norm["/void/groups/".len..];
            const slash = std.mem.findScalar(u8, tail, '/');
            const gid = if (slash) |s| tail[0..s] else tail;
            const sub = if (slash) |s| tail[s + 1 ..] else "manifest";
            return try self.readGroupLocked(caller_id, gid, sub);
        }
        return error.NotFound;
    }

    fn formatRootSummaryLocked(self: *const VoidFS, caller_id: []const u8) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        try out.print(self.gpa, "# /void (self={s})\n", .{caller_id});
        if (self.findAgentLocked(caller_id)) |idx| {
            const a = &self.agents.items[idx];
            try out.print(self.gpa, "self: scratch={d} files ({d}/{d} B), bindings={d}, inbox={d}\n", .{
                a.scratch.files.items.len,
                a.scratch.total_bytes,
                a.scratch.max_total_bytes,
                a.values.entries.items.len,
                a.inbox.items.len,
            });
        }
        try out.print(self.gpa, "agents: {d} | groups: {d} | media: {d}/{d} B\n", .{
            self.agents.items.len,
            self.groups.items.len,
            self.media_store.total_blob_bytes,
            self.media_store.max_total_bytes,
        });
        try out.appendSlice(self.gpa, "manuals: /void/manual/{index,lisp,void,mcp,agents,img,history}\n");
        return out.toOwnedSlice(self.gpa);
    }

    fn readAgentSpaceLocked(self: *VoidFS, caller_id: []const u8, target_id: []const u8, sub: []const u8, is_self: bool, now_ms: i64) Error![]u8 {
        _ = caller_id;
        const aidx = self.findAgentLocked(target_id) orelse return error.NotFound;
        const ag = &self.agents.items[aidx];
        if (sub.len == 0) {
            const pre = if (is_self) "/void/self" else try self.gpa.print("/void/agents/{s}", .{target_id});
            defer if (!is_self) self.gpa.free(pre);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.gpa);
            try out.print(self.gpa, "{s}/status\n{s}/permissions\n{s}/env\n{s}/compaction\n{s}/loop\n{s}/cron\n", .{ pre, pre, pre, pre, pre, pre });
            if (is_self) try out.print(self.gpa, "{s}/inbox\n", .{pre});
            try out.print(self.gpa, "{s}/scratch/ ({d} files)\n{s}/media/\n{s}/history/\n", .{ pre, ag.scratch.files.items.len, pre, pre });
            return out.toOwnedSlice(self.gpa);
        }
        if (std.mem.eql(u8, sub, "status")) return try self.gpa.dupe(u8, ag.status_text);
        if (std.mem.eql(u8, sub, "permissions")) return try self.gpa.dupe(u8, ag.permissions_text);
        if (std.mem.eql(u8, sub, "compaction")) return try self.gpa.dupe(u8, ag.compaction_text);
        if (std.mem.eql(u8, sub, "loop")) return try self.gpa.dupe(u8, ag.loop_text);
        if (std.mem.eql(u8, sub, "cron")) return try self.gpa.dupe(u8, ag.cron_text);
        if (std.mem.eql(u8, sub, "result")) return try self.gpa.dupe(u8, ag.result_text);
        if (std.mem.eql(u8, sub, "env")) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.gpa);
            try ag.values.formatEnvSummary(self.gpa, now_ms, &out);
            return out.toOwnedSlice(self.gpa);
        }
        if (std.mem.eql(u8, sub, "inbox")) {
            if (!is_self) return error.AccessDenied;
            return try bucket.formatSignedMsgs(self.gpa, ag.inbox.items);
        }
        if (std.mem.eql(u8, sub, "scratch")) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.gpa);
            const pre = if (is_self) "/void/self/scratch" else try self.gpa.print("/void/agents/{s}/scratch", .{target_id});
            defer if (!is_self) self.gpa.free(pre);
            try ag.scratch.formatListing(self.gpa, pre, &out);
            return out.toOwnedSlice(self.gpa);
        }
        if (std.mem.startsWith(u8, sub, "scratch/")) {
            const rel = sub["scratch/".len..];
            const fidx = ag.scratch.find(rel) orelse return error.NotFound;
            return try self.gpa.dupe(u8, ag.scratch.files.items[fidx].data);
        }
        if (std.mem.eql(u8, sub, "media")) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.gpa);
            const pre = try self.gpa.print("/void/agents/{s}/media/", .{target_id});
            defer self.gpa.free(pre);
            _ = try self.media_store.listPrefix(self.gpa, pre, &out);
            return out.toOwnedSlice(self.gpa);
        }
        if (is_self and std.mem.startsWith(u8, sub, "history")) {
            const jpath = self.session_jsonl_path orelse return error.NotFound;
            if (std.mem.eql(u8, sub, "history") or std.mem.eql(u8, sub, "history/index")) {
                return history.readIndexAlloc(self.gpa, self.io, jpath, 32 * 1024) catch |err| return mapHistoryErr(err);
            }
            if (std.mem.startsWith(u8, sub, "history/turns/")) {
                const nid = sub["history/turns/".len..];
                return history.readTurnAlloc(self.gpa, self.io, jpath, nid, 32 * 1024) catch |err| return mapHistoryErr(err);
            }
        }
        return error.NotFound;
    }

    fn readGroupLocked(self: *const VoidFS, caller_id: []const u8, gid: []const u8, sub: []const u8) Error![]u8 {
        const gidx = self.findGroupLocked(gid) orelse return error.NotFound;
        const g = &self.groups.items[gidx];
        if (!g.isMember(caller_id)) return error.AccessDenied;
        if (std.mem.eql(u8, sub, "manifest")) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.gpa);
            try out.print(self.gpa, "group: {s}\nowner: {s}\nmembers:", .{ g.id, g.owner });
            for (g.members.items) |m| try out.print(self.gpa, " {s}", .{m});
            try out.print(self.gpa, "\nboard_posts: {d}\nshared_bytes: {d}/{d}\n", .{
                g.board.items.len,
                g.shared.total_bytes,
                g.shared.max_total_bytes,
            });
            return out.toOwnedSlice(self.gpa);
        }
        if (std.mem.eql(u8, sub, "board")) return try bucket.formatSignedMsgs(self.gpa, g.board.items);
        if (std.mem.eql(u8, sub, "shared")) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.gpa);
            const pre = try self.gpa.print("/void/groups/{s}/shared", .{gid});
            defer self.gpa.free(pre);
            try g.shared.formatListing(self.gpa, pre, &out);
            return out.toOwnedSlice(self.gpa);
        }
        if (std.mem.startsWith(u8, sub, "shared/")) {
            const rel = sub["shared/".len..];
            const fidx = g.shared.find(rel) orelse return error.NotFound;
            return try self.gpa.dupe(u8, g.shared.files.items[fidx].data);
        }
        if (std.mem.eql(u8, sub, "media")) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.gpa);
            const pre = try self.gpa.print("/void/groups/{s}/media/", .{gid});
            defer self.gpa.free(pre);
            _ = try self.media_store.listPrefix(self.gpa, pre, &out);
            return out.toOwnedSlice(self.gpa);
        }
        return error.NotFound;
    }

    fn appendSignedMsg(self: *VoidFS, list: *std.ArrayList(SignedMsg), next_seq: *u64, from: []const u8, text: []const u8) Error!u64 {
        if (text.len > 16 * 1024) return error.QuotaExceeded;
        if (list.items.len >= default_max_messages) {
            var dropped = list.orderedRemove(0);
            dropped.deinit(self.gpa);
        }
        const from_dup = try self.gpa.dupe(u8, from);
        errdefer self.gpa.free(from_dup);
        const text_dup = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(text_dup);
        const seq = next_seq.*;
        next_seq.* += 1;
        try list.append(self.gpa, .{ .seq = seq, .from = from_dup, .text = text_dup });
        return seq;
    }

    fn findAgentLocked(self: *const VoidFS, id: []const u8) ?usize {
        for (self.agents.items, 0..) |a, i| if (std.mem.eql(u8, a.id, id)) return i;
        return null;
    }

    fn findGroupLocked(self: *const VoidFS, id: []const u8) ?usize {
        for (self.groups.items, 0..) |g, i| if (std.mem.eql(u8, g.id, id)) return i;
        return null;
    }
};

fn mapHistoryErr(err: history.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound => error.NotFound,
        error.InvalidPattern => error.InvalidPattern,
        error.IoFailed => error.IoFailed,
    };
}

test {
    _ = media;
    _ = manual;
    _ = store;
    _ = history;
    _ = bucket;
    _ = scripts;
    _ = @import("root_test.zig");
}
