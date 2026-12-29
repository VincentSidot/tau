//! WebSocket voice conversation endpoint (`GET /sessions/:id/voice`) and voice
//! catalog endpoint (`GET /voices`) for `tau-studio` and browser/mobile clients (`#77`).
//!
//! Powered by the shared `src/voice/` module (`#76`):
//! - One active voice WebSocket per session; a newer connection replaces the older
//!   one cleanly after notifying it with `{"type":"error","code":"replaced",...}`.
//! - Turns run as ordinary detached `SessionRun`s (`{"type":"turn","run":"..."}`)
//!   so steps, approvals, and text flow over `/sessions/:id/run/events` without
//!   duplication, and dropping the WebSocket stops speech while the turn finishes
//!   as a normal written turn.
//! - Microphone audio is kept strictly in RAM and never written to disk or logs.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const voice = @import("voice");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const turn_routes = @import("turn_routes.zig");
const voice_ts = @import("voice_turn_settings.zig");
const voice_playback = @import("voice_playback.zig");
const voice_features = @import("voice_features.zig");
const mcp_routes = @import("mcp_routes.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;

/// Handles `GET /voices`: returns the hot-reloaded voice catalog with languages and effects (`#77`, `#126`).
pub fn handleListVoices(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const offered = try d.voice_catalog.snapshotOffered(d.gpa, d.gpa, d.io, d.config.global_config_dir);
    defer voice.voices.freeVoiceEntries(d.gpa, offered);
    try routes.respondJson(d.gpa, req, .ok, voice.voices.VoicesResponse{
        .voices = offered,
        .effects = &voice.robot.effects_catalog,
    });
}

/// Active voice WebSocket connection tracked by `VoiceHub` (re-exported from `voice_features.zig`).
pub const ActiveVoiceConn = voice_features.ActiveVoiceConn;
/// Registry enforcing at most one active voice WebSocket per session (re-exported from `voice_features.zig`).
pub const VoiceHub = voice_features.VoiceHub;

/// Handles `GET /sessions/:id/voice` WebSocket upgrade and conversation loop (`#77`).
pub fn handleVoiceWs(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    sid: []const u8,
    client_fd: std.posix.fd_t,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    // 1. Validate session exists (and vault unlocked) before upgrading.
    var refs = d.engine.store.loadRefs(sid) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    refs.deinit();

    // 2. Validate WebSocket upgrade headers.
    const ws_key = switch (req.upgradeRequested()) {
        .websocket => |k_opt| k_opt orelse {
            try routes.respondError(d.gpa, req, .bad_request, "missing Sec-WebSocket-Key header");
            return;
        },
        else => {
            try routes.respondError(d.gpa, req, .upgrade_required, "WebSocket upgrade required");
            return;
        },
    };

    const sid_copy = try d.gpa.dupe(u8, sid);
    defer d.gpa.free(sid_copy);

    // 3. Complete RFC 6455 HTTP 101 WebSocket handshake.
    var ws = try req.respondWebSocket(.{ .key = ws_key });
    try ws.flush();
    req.head.keep_alive = false;

    var announcer: voice_features.TaskAnnouncer = .{
        .gpa = d.gpa,
        .io = d.io,
        .daemon = d,
        .sid = sid_copy,
    };
    announcer.start();

    var active_conn: ActiveVoiceConn = .{
        .io = d.io,
        .client_fd = client_fd,
        .ws = &ws,
        .announcer = &announcer,
    };
    const entered_voice = try d.voice_hub.register(d.gpa, d.io, sid_copy, &active_conn);
    if (entered_voice) d.notify.emitVoiceState(sid_copy, true);

    var backend_ctx: DaemonVoiceBackend = .{
        .daemon = d,
        .sid = sid_copy,
        .conn = &active_conn,
    };
    defer backend_ctx.deinit();
    var sink_ctx: WsHostSink = .{
        .gpa = d.gpa,
        .conn = &active_conn,
        .backend = &backend_ctx,
        .playback = .{ .io = d.io },
        .announcer = &announcer,
    };
    var sess_opt: ?*voice.VoiceSession = null;
    var warmed_once = false;
    var start_rejected = false;
    defer {
        active_conn.closed.store(true, .release);
        if (d.voice_hub.unregister(d.gpa, d.io, sid_copy, &active_conn)) {
            d.notify.emitVoiceState(sid_copy, false);
        }
        announcer.stopAndDeinit();
        sink_ctx.playback.abort();
        if (sess_opt) |s| {
            // Connection dropped: stop speaking while letting any active run finish as a written turn.
            s.detachTransport();
            s.deinit();
            d.gpa.destroy(s);
        }
    }

    var carry: ?u8 = null;
    var pcm_buf: [2048]i16 = undefined;
    var ws_msg_buf: std.ArrayList(u8) = .empty;
    defer ws_msg_buf.deinit(d.gpa);
    const max_ws_bytes = d.config.voice_max_message_bytes;

    while (!active_conn.closed.load(.acquire) and !d.stop_flag.load(.acquire)) {
        const msg = voice_features.readWsMessage(&ws, d.gpa, max_ws_bytes, &ws_msg_buf) catch |err| switch (err) {
            error.ConnectionClose, error.EndOfStream, error.ReadFailed => break,
            error.MessageOversize => {
                _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"image_too_large\",\"message\":\"WebSocket message exceeds size limit\"}");
                continue;
            },
            error.OutOfMemory => return error.OutOfMemory,
            error.UnexpectedOpCode, error.MissingMaskBit => break,
        };
        defer if (ws_msg_buf.capacity > 65536) ws_msg_buf.shrinkAndFree(d.gpa, 0);

        switch (msg.opcode) {
            .ping => active_conn.sendPong(msg.data),
            .binary => {
                if (sess_opt == null) {
                    if (start_rejected) continue;
                    const started = startSession(d, &backend_ctx, &sink_ctx, .{}) catch {
                        _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"init_failed\",\"message\":\"failed to start voice session\"}");
                        break;
                    };
                    sess_opt = started.sess;
                    warmed_once = started.ready;
                    announcer.setSession(sess_opt);
                }
                if (sess_opt) |s| {
                    var off: usize = 0;
                    while (off < msg.data.len) {
                        const chunk_end = @min(msg.data.len, off + pcm_buf.len * 2);
                        const n = voice.dsp.decodePcm16Le(msg.data[off..chunk_end], &carry, &pcm_buf);
                        if (n > 0) s.pushMicPcm(pcm_buf[0..n]);
                        off = chunk_end;
                    }
                }
            },
            .text => {
                const parsed = std.json.parseFromSlice(std.json.Value, d.gpa, msg.data, .{}) catch {
                    _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"bad_json\",\"message\":\"invalid JSON control message\"}");
                    continue;
                };
                defer parsed.deinit();
                if (parsed.value != .object) {
                    _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"bad_json\",\"message\":\"control message must be a JSON object\"}");
                    continue;
                }
                const obj = parsed.value.object;
                const cm = voice_ts.extractControlMsg(obj);

                if (std.mem.eql(u8, cm.type, "start")) {
                    const has_settings = backend_ctx.hasTurnSettings();
                    if (obj.get("turn")) |tv| {
                        if (tv == .null and has_settings) {
                            _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"bad_turn_settings\",\"message\":\"invalid turn settings\"}");
                            continue;
                        }
                        var ts = voice_ts.parseFromControlObject(d.gpa, obj, false) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.BadTurnSettings => {
                                if (sess_opt == null) start_rejected = true;
                                _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"bad_turn_settings\",\"message\":\"invalid turn settings\"}");
                                continue;
                            },
                        };
                        if (try mcp_routes.validateAllowedMcpForSession(d, d.gpa, sid_copy, ts.allowedToolsSlice())) |bad_msg| {
                            d.gpa.free(bad_msg);
                            ts.deinit(d.gpa);
                            if (sess_opt == null) start_rejected = true;
                            _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"bad_turn_settings\",\"message\":\"unknown MCP server in allowed_tools\"}");
                            continue;
                        }
                        if (ts.reasoning_effort == null) {
                            if (cm.thinking) |th| {
                                if (th.len > 0 and voice_ts.isValidReasoningEffort(th)) {
                                    ts.reasoning_effort = try d.gpa.dupe(u8, th);
                                }
                            }
                        }
                        backend_ctx.replaceTurnSettings(ts);
                    } else if (has_settings) {
                        if (cm.thinking) |th| {
                            if (th.len > 0) {
                                if (!voice_ts.isValidReasoningEffort(th)) {
                                    _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"bad_turn_settings\",\"message\":\"invalid turn settings\"}");
                                    continue;
                                }
                                try backend_ctx.setReasoningEffort(th);
                            }
                        }
                    } else {
                        var ts: voice_ts.TurnSettings = .{};
                        if (cm.thinking) |th| {
                            if (th.len > 0 and voice_ts.isValidReasoningEffort(th)) {
                                ts.reasoning_effort = try d.gpa.dupe(u8, th);
                            }
                        }
                        backend_ctx.replaceTurnSettings(ts);
                    }
                    start_rejected = false;
                    if (cm.announce) |ann_on| announcer.setEnabled(ann_on);
                    if (sess_opt == null) {
                        const started = startSession(d, &backend_ctx, &sink_ctx, cm) catch {
                            _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"init_failed\",\"message\":\"failed to start voice session\"}");
                            break;
                        };
                        sess_opt = started.sess;
                        warmed_once = started.ready;
                        announcer.setSession(sess_opt);
                    } else if (sess_opt) |s| {
                        applyStartUpdates(s, cm);
                        if (s.warmSync() == .ready and !warmed_once) {
                            warmed_once = true;
                            s.emitEvent(.{ .state = .idle });
                        }
                    }
                } else if (std.mem.eql(u8, cm.type, "turn_settings")) {
                    var ts = voice_ts.parseFromControlObject(d.gpa, obj, true) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.BadTurnSettings => {
                            _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"bad_turn_settings\",\"message\":\"invalid turn settings\"}");
                            continue;
                        },
                    };
                    if (try mcp_routes.validateAllowedMcpForSession(d, d.gpa, sid_copy, ts.allowedToolsSlice())) |bad_msg| {
                        d.gpa.free(bad_msg);
                        ts.deinit(d.gpa);
                        _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"bad_turn_settings\",\"message\":\"unknown MCP server in allowed_tools\"}");
                        continue;
                    }
                    backend_ctx.replaceTurnSettings(ts);
                    if (sess_opt) |s| {
                        s.setThinking("");
                        sink_ctx.sendReadyFrame(null, null);
                    }
                } else if (std.mem.eql(u8, cm.type, "talk")) {
                    if (sess_opt == null) {
                        if (start_rejected) continue;
                        const started = startSession(d, &backend_ctx, &sink_ctx, .{ .hands_free = false }) catch break;
                        sess_opt = started.sess;
                        warmed_once = started.ready;
                        announcer.setSession(sess_opt);
                    }
                    if (sess_opt) |s| s.setPtt(cm.on orelse false);
                } else if (std.mem.eql(u8, cm.type, "played")) {
                    if (sess_opt) |s| {
                        if (cm.ms) |ms| {
                            s.setPlayedMs(ms);
                            sink_ctx.playback.notePlayed(ms);
                        }
                    }
                } else if (std.mem.eql(u8, cm.type, "stop")) {
                    if (sess_opt) |s| s.stop();
                } else if (std.mem.eql(u8, cm.type, "mute")) {
                    if (sess_opt) |s| s.setMuted(cm.on orelse true);
                } else if (std.mem.eql(u8, cm.type, "replay")) {
                    if (sess_opt == null) {
                        if (start_rejected) continue;
                        const started = startSession(d, &backend_ctx, &sink_ctx, .{}) catch break;
                        sess_opt = started.sess;
                        warmed_once = started.ready;
                        announcer.setSession(sess_opt);
                    }
                    if (sess_opt) |s| {
                        s.interruptActiveNoHeard();
                        var snap_ts = try backend_ctx.snapshotTurnSettings(d.gpa);
                        defer snap_ts.deinit(d.gpa);
                        if (try voice_features.loadLastAssistantTextAlloc(d, d.gpa, sid_copy, snap_ts.branch)) |last_txt| {
                            defer d.gpa.free(last_txt);
                            sink_ctx.playback.beginTurn();
                            s.replayText(last_txt);
                        } else {
                            _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"nothing_to_replay\",\"message\":\"no assistant answer to replay\"}");
                        }
                    }
                } else if (std.mem.eql(u8, cm.type, "attach")) {
                    const imgs = voice_features.parseAttachImages(d.gpa, obj, max_ws_bytes) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.ImageTooLarge => {
                            _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"image_too_large\",\"message\":\"attached image exceeds size limit\"}");
                            continue;
                        },
                        error.BadAttach => {
                            _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"bad_attach\",\"message\":\"invalid attach images payload\"}");
                            continue;
                        },
                    };
                    const count = imgs.len;
                    backend_ctx.replacePendingImages(imgs);
                    var abuf: [64]u8 = undefined;
                    const ack = std.mem.print(&abuf, "{{\"type\":\"attached\",\"count\":{d}}}", .{count}) catch "{\"type\":\"attached\",\"count\":0}";
                    _ = active_conn.sendText(ack);
                } else {
                    _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"unknown_message\",\"message\":\"unsupported message type\"}");
                }
            },
            else => {},
        }
    }
}

fn sanitizeApprovals(raw_opt: ?[]const u8) []const u8 {
    if (raw_opt) |r| {
        if (std.mem.eql(u8, r, "deny")) return "deny";
        if (std.mem.eql(u8, r, "ask")) return "ask";
    }
    return "ask";
}

const StartedVoice = struct {
    sess: *voice.VoiceSession,
    ready: bool,
};

fn startSession(
    d: *daemon_mod.Daemon,
    backend_ctx: *DaemonVoiceBackend,
    sink_ctx: *WsHostSink,
    cm: voice_ts.ControlMsg,
) (Allocator.Error || error{ThreadSpawnFailed})!StartedVoice {
    const sess = try d.gpa.create(voice.VoiceSession);
    errdefer d.gpa.destroy(sess);

    const lang = if (cm.lang) |l| (if (l.len > 0) l else "fr") else "fr";
    const vname = if (cm.voice) |v| (if (v.len > 0) v else voice.voices.default_voice) else voice.voices.default_voice;
    const eff: voice.robot.VoiceEffect = if (cm.effect) |ef| voice.robot.VoiceEffect.parse(ef) else .none;
    const hf = cm.hands_free orelse true;
    const approvals = sanitizeApprovals(cm.approvals);

    sess.* = try voice.VoiceSession.init(
        d.gpa,
        d.io,
        .{
            .voice = vname,
            .lang = lang,
            .effect = eff,
            .speed = cm.speed orelse 1.0,
            .thinking = "",
            .hands_free = hf,
            .approvals = approvals,
            .detach_on_disconnect = true,
        },
        backend_ctx.asBackend(),
        sink_ctx.asSink(),
    );
    errdefer sess.deinit();
    try sess.start();
    const outcome = sess.warmSync();
    if (outcome == .ready) {
        sess.emitEvent(.{ .state = .idle });
    }
    return .{ .sess = sess, .ready = outcome == .ready };
}

fn applyStartUpdates(sess: *voice.VoiceSession, cm: voice_ts.ControlMsg) void {
    if (cm.lang) |l| if (l.len > 0) sess.setLang(l);
    if (cm.voice) |v| if (v.len > 0) sess.setVoice(v);
    if (cm.effect) |ef| sess.setEffect(voice.robot.VoiceEffect.parse(ef));
    if (cm.hands_free) |hf| sess.setHandsFree(hf);
    if (cm.approvals) |ap| sess.setApprovals(sanitizeApprovals(ap));
    if (cm.speed) |sp| sess.setSpeed(sp);
}

// ---- WebSocket HostSink -----------------------------------------------------

const WsHostSink = struct {
    gpa: Allocator,
    conn: *ActiveVoiceConn,
    backend: *DaemonVoiceBackend,
    playback: voice_playback.PlaybackTracker,
    announcer: ?*voice_features.TaskAnnouncer = null,
    voice_mu: std.Io.Mutex = .init,
    last_voice_buf: [64]u8 = @splat(0),
    last_voice_len: usize = 0,
    last_effect: voice.robot.VoiceEffect = .none,

    fn asSink(self: *@This()) voice.HostSink {
        return .{
            .ctx = self,
            .onPcmFn = onPcm,
            .onEventFn = onEvent,
            .onSpeechDoneFn = onSpeechDone,
        };
    }

    fn onSpeechDone(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.conn.closed.load(.acquire)) return;
        self.playback.waitUntilDone();
    }

    fn sendReadyFrame(self: *@This(), voice_override: ?[]const u8, effect_override: ?voice.robot.VoiceEffect) void {
        var vbuf: [64]u8 = undefined;
        self.voice_mu.lockUncancelable(self.conn.io);
        if (voice_override) |v| {
            const n = @min(v.len, self.last_voice_buf.len);
            @memcpy(self.last_voice_buf[0..n], v[0..n]);
            self.last_voice_len = n;
        }
        if (effect_override) |ef| {
            self.last_effect = ef;
        }
        const vlen = self.last_voice_len;
        if (vlen > 0) @memcpy(vbuf[0..vlen], self.last_voice_buf[0..vlen]);
        const eff_effect = self.last_effect;
        self.voice_mu.unlock(self.conn.io);
        const eff_voice: []const u8 = if (vlen > 0) vbuf[0..vlen] else voice.voices.default_voice;

        var stack_buf: [2048]u8 = undefined;
        var bfa = std.heap.BufferFirstAllocator.init(&stack_buf, self.gpa);
        const a = bfa.allocator();
        var snap = self.backend.snapshotTurnSettings(a) catch return;
        defer snap.deinit(a);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        voice_ts.appendReadyFrameJson(self.backend.daemon, a, &out, self.backend.sid, eff_voice, eff_effect, &snap) catch return;
        _ = self.conn.sendText(out.items);
    }

    fn onPcm(raw: *anyopaque, bytes: []const u8) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.playback.noteAudioSent(bytes.len);
        if (!self.conn.sendBinary(bytes)) {
            self.playback.abort();
            return false;
        }
        return true;
    }

    fn onEvent(raw: *anyopaque, ev: voice.VoiceEvent) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        var stack_buf: [1024]u8 = undefined;
        var bfa = std.heap.BufferFirstAllocator.init(&stack_buf, self.gpa);
        const a = bfa.allocator();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);

        switch (ev) {
            .warming => {
                _ = self.conn.sendText("{\"type\":\"warming\"}");
            },
            .ready => |r| {
                self.sendReadyFrame(r.voice, r.effect);
            },
            .state => |st| {
                if (st == .transcribing or st == .thinking) self.playback.beginTurn();
                out.print(a, "{{\"type\":\"state\",\"state\":\"{s}\"}}", .{st.wireName()}) catch return;
                _ = self.conn.sendText(out.items);
                if (st == .idle) {
                    if (self.announcer) |ann| ann.notifyStateChanged();
                }
            },
            .heard => |h| {
                out.appendSlice(a, "{\"type\":\"heard\",\"text\":") catch return;
                protocol.appendJsonString(a, &out, h.text) catch return;
                out.print(a, ",\"final\":{}", .{h.final}) catch return;
                if (h.source) |src| {
                    out.appendSlice(a, ",\"source\":") catch return;
                    protocol.appendJsonString(a, &out, src) catch return;
                }
                if (h.task_id) |tid| {
                    out.appendSlice(a, ",\"task_id\":") catch return;
                    protocol.appendJsonString(a, &out, tid) catch return;
                }
                out.append(a, '}') catch return;
                _ = self.conn.sendText(out.items);
            },
            .say => |s| {
                out.print(a, "{{\"type\":\"say\",\"from\":{d},\"to\":{d},\"at_ms\":{d}}}", .{ s.from, s.to, s.at_ms }) catch return;
                _ = self.conn.sendText(out.items);
            },
            .cut => {
                self.playback.abort();
                _ = self.conn.sendText("{\"type\":\"cut\"}");
            },
            .turn_started => |t| {
                self.playback.beginTurn();
                out.appendSlice(a, "{\"type\":\"turn\",\"run\":") catch return;
                protocol.appendJsonString(a, &out, t.run_id) catch return;
                out.append(a, '}') catch return;
                _ = self.conn.sendText(out.items);
            },
            .@"error" => |e| {
                out.appendSlice(a, "{\"type\":\"error\",\"code\":") catch return;
                protocol.appendJsonString(a, &out, e.code) catch return;
                out.appendSlice(a, ",\"message\":") catch return;
                protocol.appendJsonString(a, &out, e.message) catch return;
                if (e.component) |comp| {
                    out.appendSlice(a, ",\"component\":") catch return;
                    protocol.appendJsonString(a, &out, comp) catch return;
                }
                out.append(a, '}') catch return;
                _ = self.conn.sendText(out.items);
            },
        }
    }
};

// ---- In-process DaemonVoiceBackend ------------------------------------------

const MoodJson = struct {
    label: []const u8 = "",
    coarse: []const u8 = "",
    confidence: f32 = 0.0,
};

const SttJson = struct {
    text: []const u8 = "",
    mood: ?MoodJson = null,
};

const DecideJson = struct {
    probability: f32 = 0.0,
    noul_logit: f32 = 0.0,
    elapsed_ms: f64 = 0.0,
};

const UpstreamHealthAux = struct {
    stt_vram_mib: u64 = 0,
    tts_vram_mib: u64 = 0,
};

const UpstreamHealthCheck = struct {
    aux: UpstreamHealthAux = .{},
};

const DaemonVoiceBackend = struct {
    daemon: *daemon_mod.Daemon,
    sid: []const u8,
    conn: *ActiveVoiceConn,
    settings_mu: std.Io.Mutex = .init,
    has_turn_settings: bool = false,
    turn_settings: voice_ts.TurnSettings = .{},
    pending_images: [][]u8 = &.{},

    fn deinit(self: *@This()) void {
        self.settings_mu.lockUncancelable(self.daemon.io);
        self.turn_settings.deinit(self.daemon.gpa);
        freeImagesSlice(self.daemon.gpa, self.pending_images);
        self.pending_images = &.{};
        self.settings_mu.unlock(self.daemon.io);
    }

    fn replacePendingImages(self: *@This(), next: [][]u8) void {
        self.settings_mu.lockUncancelable(self.daemon.io);
        const old = self.pending_images;
        self.pending_images = next;
        self.settings_mu.unlock(self.daemon.io);
        freeImagesSlice(self.daemon.gpa, old);
    }

    fn takePendingImages(self: *@This()) [][]u8 {
        self.settings_mu.lockUncancelable(self.daemon.io);
        const taken = self.pending_images;
        self.pending_images = &.{};
        self.settings_mu.unlock(self.daemon.io);
        return taken;
    }

    fn freeImagesSlice(gpa: Allocator, list: [][]u8) void {
        for (list) |s| gpa.free(s);
        if (list.len > 0) gpa.free(list);
    }

    fn hasTurnSettings(self: *@This()) bool {
        self.settings_mu.lockUncancelable(self.daemon.io);
        defer self.settings_mu.unlock(self.daemon.io);
        return self.has_turn_settings;
    }

    fn replaceTurnSettings(self: *@This(), next: voice_ts.TurnSettings) void {
        self.settings_mu.lockUncancelable(self.daemon.io);
        var old = self.turn_settings;
        self.turn_settings = next;
        self.has_turn_settings = true;
        self.settings_mu.unlock(self.daemon.io);
        old.deinit(self.daemon.gpa);
    }

    fn setReasoningEffort(self: *@This(), re: []const u8) Allocator.Error!void {
        self.settings_mu.lockUncancelable(self.daemon.io);
        defer self.settings_mu.unlock(self.daemon.io);
        try self.turn_settings.setReasoningEffort(self.daemon.gpa, re);
    }

    fn snapshotTurnSettings(self: *@This(), gpa: Allocator) Allocator.Error!voice_ts.TurnSettings {
        self.settings_mu.lockUncancelable(self.daemon.io);
        defer self.settings_mu.unlock(self.daemon.io);
        return self.turn_settings.clone(gpa);
    }

    fn asBackend(self: *@This()) voice.Backend {
        return .{
            .ctx = self,
            .transcribeFn = transcribe,
            .decideFn = decide,
            .needsWarmFn = needsWarm,
            .warmFn = warm,
            .openTtsStreamFn = openTtsStream,
            .streamTtsChunkFn = streamTtsChunk,
            .runTurnFn = runTurn,
            .cancelTurnFn = cancelTurn,
            .recordHeardFn = recordHeard,
        };
    }

    fn transcribe(raw: *anyopaque, gpa: Allocator, wav: []const u8, lang: []const u8) voice.backend.BackendError!voice.backend.SttResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const trimmed_lang = std.mem.trim(u8, lang, " \t\r\n");
        var body_buf: std.ArrayList(u8) = .empty;
        defer body_buf.deinit(gpa);
        var ct: []const u8 = "audio/wav";
        var upload_bytes: []const u8 = wav;

        if (trimmed_lang.len > 0 and !std.mem.eql(u8, trimmed_lang, "auto")) {
            const boundary = "----TauVoiceWsBoundary77";
            ct = "multipart/form-data; boundary=" ++ boundary;
            try body_buf.appendSlice(
                gpa,
                "--" ++ boundary ++ "\r\n" ++
                    "Content-Disposition: form-data; name=\"file\"; filename=\"clip.wav\"\r\n" ++
                    "Content-Type: audio/wav\r\n\r\n",
            );
            try body_buf.appendSlice(gpa, wav);
            try body_buf.print(
                gpa,
                "\r\n--" ++ boundary ++ "\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n{s}\r\n--" ++ boundary ++ "--\r\n",
                .{trimmed_lang},
            );
            upload_bytes = body_buf.items;
        }

        const raw_json = self.daemon.http_llm.proxyAudioTranscriptions(gpa, upload_bytes, ct, "mood=true") catch return error.Unavailable;
        defer gpa.free(raw_json);

        var parsed = std.json.parseFromSlice(SttJson, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch return error.MalformedResponse;
        defer parsed.deinit();

        const text = try gpa.dupe(u8, parsed.value.text);
        errdefer gpa.free(text);
        var mood_opt: ?voice.backend.MoodInfo = null;
        errdefer if (mood_opt) |*m| m.deinit(gpa);
        if (parsed.value.mood) |m| {
            mood_opt = .{
                .label = if (m.label.len > 0) try gpa.dupe(u8, m.label) else &.{},
                .coarse = if (m.coarse.len > 0) try gpa.dupe(u8, m.coarse) else &.{},
                .confidence = m.confidence,
            };
        }
        return .{ .text = text, .mood = mood_opt };
    }

    fn decide(raw: *anyopaque, gpa: Allocator, preset: []const u8, wav: []const u8) voice.backend.BackendError!voice.backend.DecideResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        var qbuf: [64]u8 = undefined;
        const query = std.mem.print(&qbuf, "preset={s}", .{preset}) catch return error.HttpError;
        const raw_json = self.daemon.http_llm.proxyAudioDecide(gpa, wav, "audio/wav", query) catch return error.Unavailable;
        defer gpa.free(raw_json);

        var parsed = std.json.parseFromSlice(DecideJson, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch return error.MalformedResponse;
        defer parsed.deinit();
        return .{
            .probability = parsed.value.probability,
            .noul_logit = parsed.value.noul_logit,
            .elapsed_ms = parsed.value.elapsed_ms,
        };
    }

    fn needsWarm(raw: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const raw_h = self.daemon.http_llm.proxyHealth(self.daemon.gpa) catch return false;
        defer self.daemon.gpa.free(raw_h);
        const parsed = std.json.parseFromSlice(UpstreamHealthCheck, self.daemon.gpa, raw_h, .{ .ignore_unknown_fields = true }) catch return false;
        defer parsed.deinit();
        return parsed.value.aux.tts_vram_mib == 0 or parsed.value.aux.stt_vram_mib == 0;
    }

    fn warm(raw: *anyopaque, gpa: Allocator, voice_name: []const u8, lang: []const u8) voice.backend.WarmOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const WarmPayload = struct { voice: []const u8, language: []const u8 };
        const body = std.json.Stringify.valueAlloc(gpa, WarmPayload{
            .voice = voice_name,
            .language = lang,
        }, .{}) catch return .{ .failed = .{ .component = .voice } };
        defer gpa.free(body);

        var resp = llm.proxy.proxyJsonEndpoint(
            self.daemon.io,
            self.daemon.config.neutrino_url,
            gpa,
            "POST",
            "/v1/audio/warm",
            body,
            64 * 1024,
        ) catch return .{ .failed = .{
            .component = .voice,
            .message = gpa.dupe(u8, "voice backend unreachable") catch null,
        } };
        defer resp.deinit(gpa);

        return voice.backend.classifyWarmResponse(gpa, resp.status, resp.body);
    }

    fn openTtsStream(
        raw: *anyopaque,
        gpa: Allocator,
        voice_name: []const u8,
        lang: []const u8,
        speed: f32,
        style: ?voice.splitter.VoiceStyle,
    ) ?voice.backend.TtsStream {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const h = voice_playback.DirectTtsStream.open(gpa, self.daemon.io, self.daemon.config.neutrino_url, voice_name, lang, speed, style) orelse return null;
        return h.asStream();
    }

    fn streamTtsChunk(
        raw: *anyopaque,
        gpa: Allocator,
        text: []const u8,
        voice_name: []const u8,
        lang: []const u8,
        speed: f32,
        style: ?voice.splitter.VoiceStyle,
        cancel_flag: *const std.atomic.Value(bool),
        cb: voice.backend.PcmCallback,
    ) voice.backend.BackendError!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const SpeechPayload = struct {
            model: []const u8 = "voxtream3",
            input: []const u8,
            voice: []const u8,
            language: []const u8,
            response_format: []const u8 = "pcm",
            speed: f32,
            style: ?[]const u8 = null,
        };
        const body = try std.json.Stringify.valueAlloc(gpa, SpeechPayload{
            .input = text,
            .voice = voice_name,
            .language = lang,
            .speed = speed,
            .style = if (style) |s| s.asStr() else null,
        }, .{ .emit_null_optional_fields = false });
        defer gpa.free(body);

        const Bridge = struct {
            cancel: *const std.atomic.Value(bool),
            cb: voice.backend.PcmCallback,

            fn onChunk(ctx_ptr: *anyopaque, bytes: []const u8) bool {
                const st: *@This() = @ptrCast(@alignCast(ctx_ptr));
                if (st.cancel.load(.acquire)) return false;
                return st.cb.onBytesFn(st.cb.ctx, bytes);
            }
        };
        var b: Bridge = .{ .cancel = cancel_flag, .cb = cb };
        self.daemon.http_llm.proxyAudioSpeechStream(body, .{ .ctx = &b, .onChunkFn = Bridge.onChunk }) catch |err| switch (err) {
            error.Cancelled => return,
            else => return error.HttpError,
        };
    }

    fn runTurn(
        raw: *anyopaque,
        gpa: Allocator,
        params: voice.backend.TurnParams,
        cancel_flag: *const std.atomic.Value(bool),
        detach_flag: *const std.atomic.Value(bool),
        cb: voice.backend.TurnCallback,
    ) voice.backend.BackendError!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const d = self.daemon;

        const tap = try voice_ts.VoiceTap.create(gpa, d.io, cb, self.conn);
        var tap_released = false;
        defer if (!tap_released) tap.release();

        var ts = try self.snapshotTurnSettings(gpa);
        defer ts.deinit(gpa);
        const eff_reasoning: ?[]const u8 = ts.reasoning_effort orelse
            (if (params.reasoning_effort.len > 0) params.reasoning_effort else null);

        const eff_note: ?[]const u8 = if (voice_ts.sessionHasSpokenPersona(d, self.sid))
            null
        else
            voice.voices.spoken_turn_note;

        const is_task_wakeup = params.source != null and std.mem.eql(u8, params.source.?, "task");
        const full_dict = [_]protocol.DictatedSpan{.{ .start = 0, .end = params.content.len }};
        const eff_dict: ?[]const protocol.DictatedSpan = if (!is_task_wakeup and params.content.len > 0) &full_dict else null;

        // Consume one-shot attached pictures only on spoken user turns (never on task announcements, `#90`).
        const attached: [][]u8 = if (!is_task_wakeup) self.takePendingImages() else &.{};
        defer freeImagesSlice(self.daemon.gpa, attached);
        if (attached.len > 0) {
            _ = self.conn.sendText("{\"type\":\"attached\",\"count\":0}");
        }
        var merged_imgs: std.ArrayList([]const u8) = .empty;
        defer merged_imgs.deinit(gpa);
        for (params.images) |u| try merged_imgs.append(gpa, u);
        for (attached) |u| try merged_imgs.append(gpa, u);

        const turn_req: protocol.TurnRequest = .{
            .content = params.content,
            .note = eff_note,
            .dictated = eff_dict,
            .branch = ts.branch,
            .images = merged_imgs.items,
            .tool_mode = ts.tool_mode,
            .allowed_tools = ts.allowedToolsSlice(),
            .reasoning_effort = eff_reasoning,
            .approvals = if (params.approvals.len > 0) params.approvals else "ask",
            .source = params.source,
            .task_id = params.task_id,
            .detach = true,
        };

        const run = turn_routes.startDetachedVoiceTurnRun(
            d,
            self.sid,
            turn_req,
            tap.asEventSink(),
            tap,
            voice_ts.VoiceTap.onRunDone,
        ) catch |err| {
            // Worker was never started -> release the worker's ref too.
            tap.release();
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.SessionBusy => error.HttpError,
                error.ThreadSpawnFailed => error.Unavailable,
            };
        };
        defer run.release();

        if (cb.onRunIdFn) |on_run| {
            on_run(cb.ctx, run.run_id);
        }

        // Wait until the run completes, the user interrupts, or the WebSocket detaches.
        tap.mu.lockUncancelable(d.io);
        while (!tap.finished and !cancel_flag.load(.acquire) and !detach_flag.load(.acquire)) {
            tap.cond.waitTimeout(d.io, &tap.mu, .{
                .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
        }
        tap.detached = true;
        tap.mu.unlock(d.io);

        tap_released = true;
        tap.release();
    }

    fn cancelTurn(raw: *anyopaque, _: Allocator) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.daemon.cancelSession(self.sid);
    }

    fn recordHeard(raw: *anyopaque, _: Allocator, heard_bytes: usize) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        var rec = self.daemon.engine.store.recordHeard(self.sid, null, null, heard_bytes) catch |err| {
            log.warn("voice ws recordHeard failed for {s}: {t}", .{ self.sid, err });
            return;
        };
        rec.deinit(self.daemon.gpa);
    }
};
