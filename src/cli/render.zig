//! Output rendering, image base64 encoding, and SSE streaming printer for `tau` CLI.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

/// Writes `bytes` to stdout (flushed).
pub const writeStdout = protocol.wire.writeStdout;

/// Writes `bytes` to stderr (flushed).
pub const writeStderr = protocol.wire.writeStderr;

/// Reads a local PNG/JPEG/BMP image file and encodes it as a `data:<mime>;base64,...` URI.
pub fn encodeImageFileToDataUri(gpa: Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, ReadFailed }![]u8 {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ReadFailed,
    };
    defer gpa.free(raw);

    const mime: []const u8 = if (std.ascii.endsWithIgnoreCase(path, ".png"))
        "image/png"
    else if (std.ascii.endsWithIgnoreCase(path, ".jpg") or std.ascii.endsWithIgnoreCase(path, ".jpeg"))
        "image/jpeg"
    else if (std.ascii.endsWithIgnoreCase(path, ".bmp"))
        "image/bmp"
    else
        "application/octet-stream";

    const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
    const prefix = try gpa.print("data:{s};base64,", .{mime});
    defer gpa.free(prefix);

    const out = try gpa.alloc(u8, prefix.len + enc_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len..], raw);
    return out;
}

/// Renders a `GET /tools` JSON body in human-readable tabular form.
pub fn printToolsTable(gpa: Allocator, io: std.Io, body: []const u8) void {
    const parsed = std.json.parseFromSlice(protocol.ToolsResponse, gpa, body, .{ .ignore_unknown_fields = true }) catch {
        writeStdout(io, body);
        writeStdout(io, "\n");
        return;
    };
    defer parsed.deinit();
    var line_buf: [320]u8 = undefined;
    for (parsed.value.tools) |t| {
        const line = if (t.gpu_vram_mib > 0)
            std.mem.print(&line_buf, "{s}\t[{s} gpu={d}MiB]\t{s}\n", .{ t.name, t.source, t.gpu_vram_mib, t.description }) catch continue
        else
            std.mem.print(&line_buf, "{s}\t[{s}]\t{s}\n", .{ t.name, t.source, t.description }) catch continue;
        writeStdout(io, line);
    }
}

/// Renders one full node from `GET /sessions/:id` matching `node_id`. Returns `true` if found.
pub fn printNodeDetail(gpa: Allocator, io: std.Io, body: []const u8, node_id: []const u8, as_json: bool) bool {
    const parsed = std.json.parseFromSlice(protocol.SessionDetailResponse, gpa, body, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();

    for (parsed.value.nodes) |n| {
        if (!std.mem.eql(u8, n.id, node_id)) continue;
        if (as_json) {
            const enc = std.json.Stringify.valueAlloc(gpa, n, .{ .emit_null_optional_fields = false }) catch return false;
            defer gpa.free(enc);
            writeStdout(io, enc);
            writeStdout(io, "\n");
            return true;
        }
        var hbuf: [256]u8 = undefined;
        const hdr = std.mem.print(&hbuf, "node={s} parent={s} kind={s}\n", .{
            n.id, n.parent orelse "-", @tagName(n.kind),
        }) catch "node\n";
        writeStdout(io, hdr);
        if (n.reasoning) |r| {
            writeStdout(io, "--- reasoning ---\n");
            writeStdout(io, r);
            writeStdout(io, "\n");
        }
        if (n.tool_calls.len > 0) {
            writeStdout(io, "--- tool_calls ---\n");
            for (n.tool_calls) |tc| {
                const line = gpa.print("{s}({s}) [id={s}]\n", .{ tc.name, tc.arguments, tc.id }) catch continue;
                defer gpa.free(line);
                writeStdout(io, line);
            }
        }
        if (n.content) |c| {
            writeStdout(io, "--- content ---\n");
            writeStdout(io, c);
            writeStdout(io, "\n");
        }
        return true;
    }
    return false;
}

/// Live SSE `TurnEvent` printer used by `tau send`.
pub const SseRenderer = struct {
    gpa: Allocator,
    io: std.Io,
    json: bool,
    had_error: bool = false,
    in_delta: bool = false,

    /// Callback wired into `http.postSse`.
    pub fn onLine(ctx: *anyopaque, json_line: []const u8) void {
        const self: *SseRenderer = @ptrCast(@alignCast(ctx));
        if (self.json) {
            writeStdout(self.io, json_line);
            writeStdout(self.io, "\n");
            return;
        }
        const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.gpa, json_line, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        const ev = parsed.value;
        switch (ev.type) {
            .reasoning => {},
            .delta => {
                if (ev.text) |t| {
                    writeStdout(self.io, t);
                    self.in_delta = true;
                }
            },
            .tool_start, .tool_call_request => {
                if (self.in_delta) {
                    writeStdout(self.io, "\n");
                    self.in_delta = false;
                }
                var buf: [256]u8 = undefined;
                const msg = std.mem.print(&buf, "[tool:{s}] {s}\n", .{ ev.name orelse "?", ev.arguments orelse "" }) catch "[tool]\n";
                writeStderr(self.io, msg);
            },
            .progress, .steer_applied, .approval_required, .approval_resolved, .resync, .notice, .image_plan, .image_version, .image_audit, .image_kept, .image_stage, .image_step, .image_done, .usage => {},
            .tool_end => {
                var buf: [128]u8 = undefined;
                const msg = std.mem.print(&buf, "[tool:{s} exit={d}]\n", .{ ev.name orelse "?", ev.exit_code orelse 0 }) catch "[tool done]\n";
                writeStderr(self.io, msg);
            },
            .turn_done => {
                if (self.in_delta) writeStdout(self.io, "\n");
                var buf: [160]u8 = undefined;
                const msg = std.mem.print(&buf, "[done head={s} steps={d} prompt={d} cached={d} gen={d}]\n", .{
                    ev.head orelse "?",
                    ev.steps orelse 0,
                    ev.prompt_tokens orelse 0,
                    ev.cached_tokens orelse 0,
                    ev.completion_tokens orelse 0,
                }) catch "[done]\n";
                writeStderr(self.io, msg);
            },
            .task_progress => {
                var buf: [256]u8 = undefined;
                const msg = std.mem.print(&buf, "[task:{s} progress] {s}\n", .{
                    ev.task_id orelse "?",
                    ev.text orelse ev.message orelse "",
                }) catch "[task progress]\n";
                writeStderr(self.io, msg);
            },
            .task_done => {
                var buf: [256]u8 = undefined;
                const msg = std.mem.print(&buf, "[task:{s} status={s}] {s}\n", .{
                    ev.task_id orelse "?",
                    ev.status orelse "done",
                    ev.text orelse ev.message orelse "",
                }) catch "[task done]\n";
                writeStderr(self.io, msg);
            },
            .@"error" => {
                self.had_error = true;
                writeStderr(self.io, "tau: error: ");
                writeStderr(self.io, ev.message orelse "unknown error");
                writeStderr(self.io, "\n");
            },
        }
    }
};

/// Contract schema for the fields `tau vram` reads from `GET /vram/status` (`#45`).
pub const VramResourceView = struct {
    id: []const u8 = "",
    registered: bool = false,
    state: []const u8 = "cold",
    mode: []const u8 = "auto",
    vram_mib: u64 = 0,
    pinned_mib: u64 = 0,
    active_leases: u32 = 0,
    last_used_ms_ago: ?u64 = null,
    reloads: u32 = 0,
    evictions: u32 = 0,
};

/// Top-level payload returned by Neutrino `GET /v1/vram/status` (`#45`).
pub const VramStatusView = struct {
    card_used_mib: u64 = 0,
    card_total_mib: u64 = 0,
    ram_used_mib: u64 = 0,
    ram_total_mib: u64 = 0,
    vram_ceiling_mib: u64 = 0,
    hard_ceiling_mib: u64 = 0,
    auto_vram: bool = true,
    active_model: ?[]const u8 = null,
    loading_model: ?[]const u8 = null,
    resources: []const VramResourceView = &.{},
};

/// Formats `GET /vram/status` JSON into a human-readable table (`#45`).
pub fn formatVramStatusTable(gpa: Allocator, raw_json: []const u8) Allocator.Error![]u8 {
    const parsed = std.json.parseFromSlice(VramStatusView, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch {
        return try gpa.dupe(u8, raw_json);
    };
    defer parsed.deinit();
    const s = parsed.value;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const model_str = s.active_model orelse (s.loading_model orelse "none");
    try out.print(
        gpa,
        "VRAM card={d}/{d} MiB  ceiling={d}/{d} MiB  RAM={d}/{d} MiB  auto={}  model={s}\n",
        .{ s.card_used_mib, s.card_total_mib, s.vram_ceiling_mib, s.hard_ceiling_mib, s.ram_used_mib, s.ram_total_mib, s.auto_vram, model_str },
    );
    if (s.resources.len == 0) {
        try out.appendSlice(gpa, "(no resources reported)");
        return out.toOwnedSlice(gpa);
    }
    try out.appendSlice(gpa, "RESOURCE        WHERE   SIZE               MODE        ACTIVITY\n");
    for (s.resources) |r| {
        const where: []const u8 = if (r.vram_mib > 0)
            "vram"
        else if (r.pinned_mib > 0)
            "ram"
        else
            r.state;

        var sz_buf: [48]u8 = undefined;
        const size_str = if (r.vram_mib > 0 and r.pinned_mib > 0)
            std.mem.print(&sz_buf, "{d}M+{d}M ram", .{ r.vram_mib, r.pinned_mib }) catch "?"
        else if (r.vram_mib > 0)
            std.mem.print(&sz_buf, "{d} MiB", .{r.vram_mib}) catch "?"
        else if (r.pinned_mib > 0)
            std.mem.print(&sz_buf, "{d} MiB", .{r.pinned_mib}) catch "?"
        else
            "0 MiB";

        var act_buf: [48]u8 = undefined;
        const act_str = if (r.active_leases > 0)
            std.mem.print(&act_buf, "active({d})", .{r.active_leases}) catch "active"
        else if (r.last_used_ms_ago) |ago|
            std.mem.print(&act_buf, "{d}s ago", .{ago / 1000}) catch "idle"
        else if (r.reloads > 0 or r.evictions > 0)
            std.mem.print(&act_buf, "rel={d} ev={d}", .{ r.reloads, r.evictions }) catch "idle"
        else if (r.registered)
            "idle"
        else
            "unreg";

        try out.print(gpa, "{s: <15} {s: <7} {s: <18} {s: <11} {s}\n", .{ r.id, where, size_str, r.mode, act_str });
    }
    return out.toOwnedSlice(gpa);
}

/// Formats `GET /tasks?session_id=...` into one readable line per task (`#46`).
pub fn formatTasksTable(gpa: Allocator, raw_json: []const u8) Allocator.Error![]u8 {
    const parsed = std.json.parseFromSlice(protocol.TasksListResponse, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch {
        return try gpa.dupe(u8, raw_json);
    };
    defer parsed.deinit();
    if (parsed.value.tasks.len == 0) {
        return try gpa.dupe(u8, "no background tasks for this session");
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (parsed.value.tasks, 0..) |t, i| {
        if (i > 0) try out.append(gpa, '\n');
        const dur_s: i64 = if (t.elapsed_s > 0)
            t.elapsed_s
        else if (t.finished_ts) |ft|
            @max(@as(i64, 0), ft - t.created_ts)
        else
            0;
        const goal_clip = t.goal[0..@min(t.goal.len, 72)];
        try out.print(gpa, "{s}  [{s}]  steps={d}  {d}s  {s}", .{
            t.id, @tagName(t.status), t.steps, dur_s, goal_clip,
        });
    }
    return out.toOwnedSlice(gpa);
}

/// Formats `GET /sessions/:id` into a branch + node tree view with active branch marked (`#46`).
pub fn formatSessionTree(gpa: Allocator, raw_json: []const u8, fallback_branch: []const u8) Allocator.Error![]u8 {
    const parsed = std.json.parseFromSlice(protocol.SessionDetailResponse, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch {
        return try gpa.dupe(u8, raw_json);
    };
    defer parsed.deinit();
    const d = parsed.value;
    const active = if (d.summary.branch.len > 0) d.summary.branch else fallback_branch;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "Session {s}  ({d} nodes, active={s})\nBranches:\n", .{ d.summary.id, d.nodes.len, active });
    if (d.branches.len == 0) {
        try out.print(gpa, "  * {s} -> {s}\n", .{ active, d.summary.head });
    } else {
        for (d.branches) |br| {
            const mark: []const u8 = if (std.mem.eql(u8, br.name, active)) "*" else " ";
            try out.print(gpa, "  {s} {s} -> {s}\n", .{ mark, br.name, br.head });
        }
    }
    try out.appendSlice(gpa, "Nodes:\n");
    for (d.nodes) |n| {
        const preview_raw = n.content orelse (n.tool_name orelse "");
        const clip = preview_raw[0..@min(preview_raw.len, 56)];
        var flat: [64]u8 = undefined;
        var flen: usize = 0;
        for (clip) |ch| {
            flat[flen] = if (ch == '\n' or ch == '\r' or ch == '\t') ' ' else ch;
            flen += 1;
        }
        try out.print(gpa, "  {s} (<- {s}) [{s}] {s}\n", .{
            n.id, n.parent orelse "root", @tagName(n.kind), flat[0..flen],
        });
    }
    return out.toOwnedSlice(gpa);
}

/// Formats `GET /search` results into grouped human-readable lines (`#51`).
pub fn formatSearchResults(gpa: Allocator, raw_json: []const u8) Allocator.Error![]u8 {
    const parsed = std.json.parseFromSlice(protocol.timeline.SearchResponse, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch {
        return try gpa.dupe(u8, raw_json);
    };
    defer parsed.deinit();
    if (parsed.value.hits.len == 0) {
        return try gpa.dupe(u8, "no matching sessions found");
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (parsed.value.hits, 0..) |h, i| {
        if (i > 0) try out.append(gpa, '\n');
        const loc = h.node_id orelse "title";
        const title_s = h.title orelse "-";
        try out.print(gpa, "{s} ({s}) [{s}:{s}] {s}", .{
            h.session_id, title_s, h.kind, loc, h.snippet,
        });
    }
    if (parsed.value.next_cursor) |cur| {
        try out.print(gpa, "\n(more results available; cursor={s})", .{cur});
    }
    return out.toOwnedSlice(gpa);
}

test "formatVramStatusTable parses neutrino /v1/vram/status contract (#45)" {
    const gpa = std.testing.allocator;
    const sample =
        \\{"card_used_mib":0,"card_total_mib":24576,"ram_used_mib":12000,"ram_total_mib":64000,"vram_ceiling_mib":22000,"hard_ceiling_mib":22528,"auto_vram":true,"active_model":null,"resources":[{"id":"audio.tts","registered":true,"state":"cold","mode":"auto","vram_mib":0,"pinned_mib":708,"active_leases":0},{"id":"image.dit","registered":true,"state":"hot","mode":"ephemeral","vram_mib":8192,"pinned_mib":0,"active_leases":1}]}
    ;
    const tbl = try formatVramStatusTable(gpa, sample);
    defer gpa.free(tbl);
    try std.testing.expect(std.mem.find(u8, tbl, "ceiling=22000/22528 MiB") != null);
    try std.testing.expect(std.mem.find(u8, tbl, "audio.tts") != null);
    try std.testing.expect(std.mem.find(u8, tbl, "708 MiB") != null);
    try std.testing.expect(std.mem.find(u8, tbl, "image.dit") != null);
    try std.testing.expect(std.mem.find(u8, tbl, "active(1)") != null);
}
