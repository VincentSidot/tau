//! Non-blocking `/model` discovery, hot-swap (`POST /models/load`), and unload
//! (`POST /models/unload`) helpers for `tau chat` (`#27`).

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const args_mod = @import("args.zig");
const render = @import("render.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const log = std.log.scoped(.chat);
const Allocator = std.mem.Allocator;

/// Arena-owned snapshot returned by `GET /models` (`.allocate = .alloc_always`, zero UAF).
pub const OwnedModelsSnapshot = struct {
    arena: std.heap.ArenaAllocator,
    active_model: []const u8 = "none",
    models: []const protocol.ModelInfo = &.{},

    /// Releases all cloned strings and slice storage.
    pub fn deinit(self: *OwnedModelsSnapshot) void {
        self.arena.deinit();
    }
};

/// Result pushed back to `ChatTuiModel` after an async `POST /models/{load,unload}`.
pub const ModelActionEvent = struct {
    ok: bool,
    unloaded: bool = false,
    model: []u8,
    message: []u8,

    /// Releases owned strings.
    pub fn deinit(self: *ModelActionEvent, gpa: Allocator) void {
        gpa.free(self.model);
        gpa.free(self.message);
    }
};

/// Parsed `/model ...` slash command intent.
pub const ModelSlashAction = union(enum) {
    open_picker,
    load: struct { model: []const u8, force: bool = false },
    unload: struct { force: bool = false },
};

/// Parses `/model` arguments (`""`, `"unload [--force]"`, `"[switch|use] <id> [--force]"`).
pub fn parseModelSlashArg(arg_opt: ?[]const u8) ModelSlashAction {
    const raw = std.mem.trim(u8, arg_opt orelse "", " \t\r\n");
    if (raw.len == 0 or std.mem.eql(u8, raw, "list") or std.mem.eql(u8, raw, "ls")) {
        return .open_picker;
    }

    var force = false;
    var target: ?[]const u8 = null;
    var is_unload = false;
    var it = std.mem.tokenizeAny(u8, raw, " \t");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "--force") or std.mem.eql(u8, tok, "-f")) {
            force = true;
        } else if (std.mem.eql(u8, tok, "unload")) {
            is_unload = true;
        } else if (std.mem.eql(u8, tok, "switch") or std.mem.eql(u8, tok, "use") or std.mem.eql(u8, tok, "load")) {
            continue;
        } else if (target == null) {
            target = tok;
        }
    }
    if (is_unload) return .{ .unload = .{ .force = force } };
    if (target) |m| return .{ .load = .{ .model = m, .force = force } };
    return .open_picker;
}

/// Parses a `GET /models` JSON body into a self-contained `OwnedModelsSnapshot`.
pub fn parseModelsSnapshot(gpa: Allocator, body: []const u8) ?OwnedModelsSnapshot {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(
        protocol.ModelsListResponse,
        arena.allocator(),
        body,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    ) catch {
        arena.deinit();
        return null;
    };
    return .{
        .arena = arena,
        .active_model = parsed.active_model,
        .models = parsed.models,
    };
}

/// Fetches `GET /models` synchronously from `tau daemon`.
pub fn fetchModelsOnce(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint) ?OwnedModelsSnapshot {
    var resp = http.requestJson(gpa, io, endpoint, "GET", "/models", null) catch return null;
    defer resp.deinit(gpa);
    if (resp.status != 200) return null;
    return parseModelsSnapshot(gpa, resp.body);
}

/// Async worker fetching `GET /models` and pushing `.models_snapshot` onto `queue`.
pub fn fetchModelsAsync(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    queue: *std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent)),
) void {
    if (fetchModelsOnce(gpa, io, endpoint)) |snap| {
        queue.putOne(io, .{ .custom = .{ .models_snapshot = snap } }) catch {
            var s = snap;
            s.deinit();
        };
    } else {
        const msg = gpa.dupe(u8, "failed to list models from daemon (GET /models)") catch return;
        queue.putOne(io, .{ .custom = .{ .system_note = msg } }) catch gpa.free(msg);
    }
}

/// Async worker invoking `POST /models/load`, refreshing telemetry, and pushing `.model_action_done`.
pub fn postLoadModelAsync(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    model_id: []u8,
    session_id: []u8,
    force: bool,
    queue: *std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent)),
) void {
    defer gpa.free(model_id);
    defer gpa.free(session_id);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.ModelLoadRequest{
        .model = model_id,
        .session_id = session_id,
        .force = force,
    }, .{ .emit_null_optional_fields = false }) catch return;
    defer gpa.free(body);

    var ok = false;
    var msg_buf: [256]u8 = undefined;
    var msg: []const u8 = "model load failed";

    if (http.requestJson(gpa, io, endpoint, "POST", "/models/load", body)) |*resp_c| {
        var resp = resp_c.*;
        defer resp.deinit(gpa);
        if (resp.status == 200) {
            ok = true;
            msg = std.mem.print(&msg_buf, "loaded model: {s}", .{model_id}) catch "model loaded";
        } else if (resp.status == 409) {
            msg = "model swap blocked (409: active turn/sub-agent) — retry with --force";
        } else if (resp.status == 404) {
            msg = std.mem.print(&msg_buf, "unknown model preset: {s}", .{model_id}) catch "unknown model preset";
        } else {
            msg = std.mem.print(&msg_buf, "model load failed (HTTP {d})", .{resp.status}) catch "model load failed";
        }
    } else |err| {
        log.warn("async model load failed: {t}", .{err});
        msg = "failed to reach daemon for /models/load";
    }

    if (ok) {
        if (chat_stream.fetchTelemetryOnce(gpa, io, endpoint)) |snap| {
            queue.putOne(io, .{ .custom = .{ .telemetry = snap } }) catch |err| {
                log.debug("post-load telemetry push skipped: {t}", .{err});
            };
        }
    }
    const ev: ModelActionEvent = .{
        .ok = ok,
        .unloaded = false,
        .model = gpa.dupe(u8, model_id) catch return,
        .message = gpa.dupe(u8, msg) catch return,
    };
    queue.putOne(io, .{ .custom = .{ .model_action_done = ev } }) catch {
        var e = ev;
        e.deinit(gpa);
    };
}

/// Async worker invoking `POST /models/unload`, refreshing telemetry, and pushing `.model_action_done`.
pub fn postUnloadModelAsync(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    force: bool,
    queue: *std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent)),
) void {
    const body = std.json.Stringify.valueAlloc(gpa, protocol.ModelUnloadRequest{
        .force = force,
    }, .{ .emit_null_optional_fields = false }) catch return;
    defer gpa.free(body);

    var ok = false;
    var msg: []const u8 = "model unload failed";
    if (http.requestJson(gpa, io, endpoint, "POST", "/models/unload", body)) |*resp_c| {
        var resp = resp_c.*;
        defer resp.deinit(gpa);
        if (resp.status == 200) {
            ok = true;
            msg = "model unloaded (0 MiB LLM VRAM)";
        } else if (resp.status == 409) {
            msg = "unload blocked (409: active turn/sub-agent) — retry with /model unload --force";
        } else {
            msg = "model unload failed";
        }
    } else |err| {
        log.warn("async model unload failed: {t}", .{err});
    }

    if (ok) {
        if (chat_stream.fetchTelemetryOnce(gpa, io, endpoint)) |snap| {
            queue.putOne(io, .{ .custom = .{ .telemetry = snap } }) catch |err| {
                log.debug("post-unload telemetry push skipped: {t}", .{err});
            };
        }
    }
    const ev: ModelActionEvent = .{
        .ok = ok,
        .unloaded = true,
        .model = gpa.dupe(u8, "none") catch return,
        .message = gpa.dupe(u8, msg) catch return,
    };
    queue.putOne(io, .{ .custom = .{ .model_action_done = ev } }) catch {
        var e = ev;
        e.deinit(gpa);
    };
}

/// Stateful TUI controller for `/model` modal, live hot-swap indicator, and owned active-model string.
pub const ModelUiState = struct {
    modal: tui.widgets.ModelModal = .{},
    snapshot: ?OwnedModelsSnapshot = null,
    loading_buf: [64]u8 = @splat(0),
    loading_len: u8 = 0,
    active_buf: [64]u8 = @splat(0),
    active_len: u8 = 0,

    /// Releases the cached `GET /models` arena snapshot.
    pub fn deinit(self: *ModelUiState) void {
        self.modal.models = &.{};
        self.modal.active_model = "none";
        if (self.snapshot) |*snap| {
            snap.deinit();
            self.snapshot = null;
        }
    }

    /// Returns the model ID currently being loaded/swapped (empty when idle).
    pub fn loadingSlice(self: *const ModelUiState) []const u8 {
        return self.loading_buf[0..self.loading_len];
    }

    /// Returns true while a non-blocking model load/unload is in flight.
    pub fn isLoading(self: *const ModelUiState) bool {
        return self.loading_len > 0;
    }

    /// Marks `model_id` as actively loading in the status bar.
    pub fn setLoading(self: *ModelUiState, model_id: []const u8) void {
        const n = @min(model_id.len, self.loading_buf.len);
        @memcpy(self.loading_buf[0..n], model_id[0..n]);
        self.loading_len = @intCast(n);
    }

    /// Clears the in-flight loading indicator.
    pub fn clearLoading(self: *ModelUiState) void {
        self.loading_len = 0;
    }

    /// Returns the last dynamically selected active model ID (or `null` if unchanged from startup).
    pub fn activeModelSlice(self: *const ModelUiState) ?[]const u8 {
        return if (self.active_len > 0) self.active_buf[0..self.active_len] else null;
    }

    /// Stores the active model ID into inline storage (zero heap ownership issues).
    pub fn setActiveModel(self: *ModelUiState, model_id: []const u8) void {
        const n = @min(model_id.len, self.active_buf.len);
        @memcpy(self.active_buf[0..n], model_id[0..n]);
        self.active_len = @intCast(n);
    }

    /// Opens the interactive `/model` picker modal and starts an async `GET /models` refresh.
    pub fn openPicker(
        self: *ModelUiState,
        model: *chat_tui.ChatTuiModel,
        ctx: *tui.app.Context(chat_stream.ChatAsyncEvent),
    ) void {
        model.autocomplete_open = false;
        self.modal.open = true;
        if (self.snapshot) |*snap| {
            self.modal.show(snap.models, snap.active_model);
        } else {
            self.modal.loading = model.enable_network;
        }
        if (model.enable_network) {
            ctx.spawn(fetchModelsAsync, .{
                model.gpa, ctx.io, model.state.endpoint, ctx.queue,
            }) catch |err| {
                log.debug("async /models fetch skipped: {t}", .{err});
                self.modal.loading = false;
            };
        }
    }

    /// Starts a non-blocking `POST /models/load` hot-swap.
    pub fn startLoad(
        self: *ModelUiState,
        model: *chat_tui.ChatTuiModel,
        model_id: []const u8,
        force: bool,
        ctx: *tui.app.Context(chat_stream.ChatAsyncEvent),
    ) void {
        self.setLoading(model_id);
        var buf: [128]u8 = undefined;
        const t = std.mem.print(&buf, "loading {s}…", .{model_id}) catch "loading model…";
        model.setToast(.info, t);
        if (!model.enable_network) {
            self.clearLoading();
            self.setActiveModel(model_id);
            model.telemetry.setModel(model_id);
            return;
        }
        const mid = model.gpa.dupe(u8, model_id) catch {
            self.clearLoading();
            return;
        };
        const sid = model.gpa.dupe(u8, model.state.session_id) catch {
            model.gpa.free(mid);
            self.clearLoading();
            return;
        };
        ctx.spawn(postLoadModelAsync, .{
            model.gpa, ctx.io, model.state.endpoint, mid, sid, force, ctx.queue,
        }) catch {
            model.gpa.free(mid);
            model.gpa.free(sid);
            self.clearLoading();
            model.setToast(.err, "failed to spawn model load worker");
        };
    }

    /// Starts a non-blocking `POST /models/unload` VRAM reclaim.
    pub fn startUnload(
        self: *ModelUiState,
        model: *chat_tui.ChatTuiModel,
        force: bool,
        ctx: *tui.app.Context(chat_stream.ChatAsyncEvent),
    ) void {
        self.setLoading("unloading");
        model.setToast(.info, "unloading active LLM…");
        if (!model.enable_network) {
            self.clearLoading();
            self.setActiveModel("none");
            model.telemetry.setModel("none");
            model.telemetry.max_ctx = 0;
            return;
        }
        ctx.spawn(postUnloadModelAsync, .{
            model.gpa, ctx.io, model.state.endpoint, force, ctx.queue,
        }) catch {
            self.clearLoading();
            model.setToast(.err, "failed to spawn model unload worker");
        };
    }

    /// Handles `/model ...` inside `ChatTuiModel`.
    pub fn handleSlash(
        self: *ModelUiState,
        model: *chat_tui.ChatTuiModel,
        arg_opt: ?[]const u8,
        ctx: *tui.app.Context(chat_stream.ChatAsyncEvent),
    ) void {
        switch (parseModelSlashArg(arg_opt)) {
            .open_picker => self.openPicker(model, ctx),
            .load => |l| self.startLoad(model, l.model, l.force, ctx),
            .unload => |u| self.startUnload(model, u.force, ctx),
        }
    }

    /// Routes keyboard events when `self.modal.open` is true.
    pub fn handleKey(
        self: *ModelUiState,
        model: *chat_tui.ChatTuiModel,
        k: tui.input.KeyEvent,
        ctx: *tui.app.Context(chat_stream.ChatAsyncEvent),
    ) bool {
        if (!self.modal.open) return false;
        switch (self.modal.handleKey(k)) {
            .none => return false,
            .consumed => {
                ctx.markDirty();
                return true;
            },
            .load => |l| {
                self.startLoad(model, l.model, l.force, ctx);
                ctx.markDirty();
                return true;
            },
            .unload => |u| {
                self.startUnload(model, u.force, ctx);
                ctx.markDirty();
                return true;
            },
        }
    }

    /// Installs a freshly fetched `GET /models` snapshot into the modal cleanly.
    pub fn applySnapshot(self: *ModelUiState, snap: OwnedModelsSnapshot) void {
        self.modal.models = &.{};
        self.modal.active_model = "none";
        if (self.snapshot) |*old| old.deinit();
        self.snapshot = snap;
        const cur = &self.snapshot.?;
        if (self.modal.open) {
            self.modal.show(cur.models, cur.active_model);
        } else {
            self.modal.models = cur.models;
            self.modal.active_model = cur.active_model;
            self.modal.loading = false;
        }
    }

    /// Applies an async `POST /models/{load,unload}` completion event.
    pub fn applyActionDone(self: *ModelUiState, model: *chat_tui.ChatTuiModel, ev_val: ModelActionEvent) void {
        var ev = ev_val;
        defer ev.deinit(model.gpa);
        self.clearLoading();
        if (ev.ok) {
            self.setActiveModel(ev.model);
            model.telemetry.setModel(ev.model);
            if (ev.unloaded) model.telemetry.max_ctx = 0;
            model.setToast(.success, ev.message);
        } else {
            model.setToast(.err, ev.message);
        }
    }
};

/// Executes `tau models [use <id> | unload]` synchronously against `endpoint` and prints output.
pub fn runCliModels(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    action: args_mod.ModelAction,
    model_id: ?[]const u8,
    session_id: ?[]const u8,
    force: bool,
    json_out: bool,
) u8 {
    switch (action) {
        .list => {
            var resp = http.requestJson(gpa, io, endpoint, "GET", "/models", null) catch {
                render.writeStderr(io, "tau: daemon is not running (start with: tau daemon)\n");
                return 1;
            };
            defer resp.deinit(gpa);
            if (json_out or resp.status != 200) {
                render.writeStdout(io, resp.body);
                render.writeStdout(io, "\n");
                return if (resp.status == 200) 0 else 1;
            }
            var snap = parseModelsSnapshot(gpa, resp.body) orelse {
                render.writeStdout(io, resp.body);
                render.writeStdout(io, "\n");
                return 0;
            };
            defer snap.deinit();
            if (snap.models.len == 0) {
                render.writeStdout(io, "(no model presets configured)\n");
                return 0;
            }
            var line_buf: [320]u8 = undefined;
            for (snap.models) |m| {
                const mark: []const u8 = if (m.status == .loaded) "*" else " ";
                var ctx_b: [16]u8 = undefined;
                const ctx_s = if (m.max_model_len > 0) protocol.fmt.formatTokensCompact(&ctx_b, m.max_model_len) else "-";
                const vis_s: []const u8 = if (m.vision) "vision" else "text";
                const line = std.mem.print(&line_buf, "{s} {s}\t[{s}]\t{s}\tctx={s}\t{s}\tvram={d}MiB\n", .{
                    mark, m.id, m.status.label(), m.architecture, ctx_s, vis_s, m.vram_mib,
                }) catch continue;
                render.writeStdout(io, line);
            }
            return 0;
        },
        .use => {
            const id = model_id orelse {
                render.writeStderr(io, "usage: tau models use <model_id> [--force]\n");
                return 2;
            };
            const body = std.json.Stringify.valueAlloc(gpa, protocol.ModelLoadRequest{
                .model = id,
                .session_id = session_id,
                .force = force,
            }, .{ .emit_null_optional_fields = false }) catch return 1;
            defer gpa.free(body);
            var resp = http.requestJson(gpa, io, endpoint, "POST", "/models/load", body) catch {
                render.writeStderr(io, "tau: daemon is not running (start with: tau daemon)\n");
                return 1;
            };
            defer resp.deinit(gpa);
            if (json_out or resp.status != 200) {
                render.writeStdout(io, resp.body);
                render.writeStdout(io, "\n");
                return if (resp.status == 200) 0 else 1;
            }
            var buf: [160]u8 = undefined;
            const line = std.mem.print(&buf, "loaded model: {s}\n", .{id}) catch "loaded\n";
            render.writeStdout(io, line);
            return 0;
        },
        .unload => {
            const body = std.json.Stringify.valueAlloc(gpa, protocol.ModelUnloadRequest{
                .force = force,
            }, .{ .emit_null_optional_fields = false }) catch return 1;
            defer gpa.free(body);
            var resp = http.requestJson(gpa, io, endpoint, "POST", "/models/unload", body) catch {
                render.writeStderr(io, "tau: daemon is not running (start with: tau daemon)\n");
                return 1;
            };
            defer resp.deinit(gpa);
            if (json_out or resp.status != 200) {
                render.writeStdout(io, resp.body);
                render.writeStdout(io, "\n");
                return if (resp.status == 200) 0 else 1;
            }
            render.writeStdout(io, "unloaded active LLM (0 MiB VRAM)\n");
            return 0;
        },
    }
}

test "parseModelSlashArg parses list, load, switch, unload and --force" {
    try std.testing.expectEqual(ModelSlashAction.open_picker, parseModelSlashArg(null));
    try std.testing.expectEqual(ModelSlashAction.open_picker, parseModelSlashArg("  list "));

    const a1 = parseModelSlashArg("qwen4-35b-a3b");
    try std.testing.expectEqualStrings("qwen4-35b-a3b", a1.load.model);
    try std.testing.expect(!a1.load.force);

    const a2 = parseModelSlashArg("switch nemochonk-nano-95b-a7b --force");
    try std.testing.expectEqualStrings("nemochonk-nano-95b-a7b", a2.load.model);
    try std.testing.expect(a2.load.force);

    const a3 = parseModelSlashArg("unload -f");
    try std.testing.expect(a3.unload.force);
}

test "parseModelsSnapshot owns all strings after HTTP buffer is poisoned and freed" {
    const gpa = std.testing.allocator;
    const raw = try gpa.dupe(u8,
        \\{"active_model":"qwen4-35b-a3b","models":[{"id":"qwen4-35b-a3b","architecture":"qwen4_moe","max_model_len":262144,"vision":true,"status":"loaded","vram_mib":18200,"description":"Fast Qwen4 MoE"}]}
    );
    var freed = false;
    errdefer if (!freed) gpa.free(raw);
    var snap = parseModelsSnapshot(gpa, raw) orelse return error.TestUnexpectedResult;
    defer snap.deinit();

    @memset(raw, 0xAA);
    gpa.free(raw);
    freed = true;

    try std.testing.expectEqualStrings("qwen4-35b-a3b", snap.active_model);
    try std.testing.expectEqual(@as(usize, 1), snap.models.len);
    try std.testing.expectEqualStrings("qwen4-35b-a3b", snap.models[0].id);
    try std.testing.expectEqual(protocol.ModelStatus.loaded, snap.models[0].status);
    try std.testing.expectEqual(@as(u64, 18200), snap.models[0].vram_mib);
}

test "tau models CLI argument parser covers list, use, unload and --force" {
    const m1 = try args_mod.parseArgs(&.{"models"});
    try std.testing.expectEqual(args_mod.ModelAction.list, m1.models.action);
    const m2 = try args_mod.parseArgs(&.{ "models", "use", "nemochonk-nano-95b-a7b", "--force" });
    try std.testing.expectEqual(args_mod.ModelAction.use, m2.models.action);
    try std.testing.expectEqualStrings("nemochonk-nano-95b-a7b", m2.models.model_id.?);
    try std.testing.expect(m2.models.force);
    const m3 = try args_mod.parseArgs(&.{ "models", "unload", "-f", "--json" });
    try std.testing.expectEqual(args_mod.ModelAction.unload, m3.models.action);
    try std.testing.expect(m3.models.force);
    try std.testing.expect(m3.models.conn.json);
}
