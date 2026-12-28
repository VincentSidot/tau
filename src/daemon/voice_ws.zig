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
const builtin = @import("builtin");
const protocol = @import("protocol");
const llm = @import("llm");
const voice = @import("voice");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const turn_routes = @import("turn_routes.zig");
const voice_ts = @import("voice_turn_settings.zig");
const voice_playback = @import("voice_playback.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;

/// Handles `GET /voices`: returns the canonical voice catalog with languages (`#77`).
pub fn handleListVoices(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    try routes.respondJson(d.gpa, req, .ok, voice.voices.VoicesResponse{});
}

/// Active voice WebSocket connection tracked by `VoiceHub` (one per session).
pub const ActiveVoiceConn = struct {
    io: std.Io,
    client_fd: std.posix.fd_t,
    ws: *std.http.Server.WebSocket,
    write_mu: std.Io.Mutex = .init,
    closed: std.atomic.Value(bool) = .init(false),
    replaced: std.atomic.Value(bool) = .init(false),

    /// Sends one JSON text WebSocket frame (thread-safe).
    pub fn sendText(self: *ActiveVoiceConn, json: []const u8) bool {
        if (self.closed.load(.acquire)) return false;
        self.write_mu.lockUncancelable(self.io);
        defer self.write_mu.unlock(self.io);
        if (self.closed.load(.acquire)) return false;
        self.ws.writeMessage(json, .text) catch {
            self.closed.store(true, .release);
            return false;
        };
        return true;
    }

    /// Sends one binary WebSocket frame (PCM16 mono 24 kHz, thread-safe).
    pub fn sendBinary(self: *ActiveVoiceConn, data: []const u8) bool {
        if (self.closed.load(.acquire)) return false;
        self.write_mu.lockUncancelable(self.io);
        defer self.write_mu.unlock(self.io);
        if (self.closed.load(.acquire)) return false;
        self.ws.writeMessage(data, .binary) catch {
            self.closed.store(true, .release);
            return false;
        };
        return true;
    }

    /// Sends a WebSocket pong frame in response to a client ping (thread-safe).
    pub fn sendPong(self: *ActiveVoiceConn, payload: []const u8) void {
        if (self.closed.load(.acquire)) return;
        self.write_mu.lockUncancelable(self.io);
        defer self.write_mu.unlock(self.io);
        if (self.closed.load(.acquire)) return;
        self.ws.writeMessage(payload, .pong) catch {
            self.closed.store(true, .release);
        };
    }

    /// Notifies an older connection that a newer one took over and closes its socket.
    pub fn notifyReplacedAndClose(self: *ActiveVoiceConn) void {
        self.replaced.store(true, .release);
        self.write_mu.lockUncancelable(self.io);
        if (!self.closed.swap(true, .acq_rel)) {
            self.ws.writeMessage(
                "{\"type\":\"error\",\"code\":\"replaced\",\"message\":\"replaced by a newer voice connection\"}",
                .text,
            ) catch |err| {
                log.debug("voice replace notice write ignored: {t}", .{err});
            };
            self.ws.writeMessage(&.{}, .connection_close) catch |err| {
                log.debug("voice replace close frame ignored: {t}", .{err});
            };
        }
        self.write_mu.unlock(self.io);
        shutdownSocket(self.client_fd);
    }

    /// Forces shutdown of the socket during daemon shutdown.
    pub fn forceClose(self: *ActiveVoiceConn) void {
        self.closed.store(true, .release);
        shutdownSocket(self.client_fd);
    }
};

/// Registry enforcing at most one active voice WebSocket per session (`#77`).
pub const VoiceHub = struct {
    mu: std.Io.Mutex = .init,
    conns: std.StringHashMapUnmanaged(*ActiveVoiceConn) = .empty,

    /// Registers `conn` for `sid`, notifying and closing any previous connection on `sid`.
    pub fn register(
        self: *VoiceHub,
        gpa: Allocator,
        io: std.Io,
        sid: []const u8,
        conn: *ActiveVoiceConn,
    ) Allocator.Error!void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.conns.getEntry(sid)) |entry| {
            const old = entry.value_ptr.*;
            entry.value_ptr.* = conn;
            // Notify and close while `mu` is held so `old`'s `defer unregister()`
            // cannot unwind its stack frame before `notifyReplacedAndClose` finishes.
            old.notifyReplacedAndClose();
            return;
        }
        const key_dup = try gpa.dupe(u8, sid);
        errdefer gpa.free(key_dup);
        try self.conns.put(gpa, key_dup, conn);
    }

    /// Removes `conn` from the hub if it is still the registered connection for `sid`.
    pub fn unregister(self: *VoiceHub, gpa: Allocator, io: std.Io, sid: []const u8, conn: *ActiveVoiceConn) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.conns.getEntry(sid)) |entry| {
            if (entry.value_ptr.* == conn) {
                const key = entry.key_ptr.*;
                _ = self.conns.remove(sid);
                gpa.free(key);
            }
        }
    }

    /// Forces all active voice WebSockets closed during daemon shutdown.
    pub fn closeAll(self: *VoiceHub, io: std.Io) void {
        self.mu.lockUncancelable(io);
        var it = self.conns.valueIterator();
        while (it.next()) |conn_ptr| {
            conn_ptr.*.forceClose();
        }
        self.mu.unlock(io);
    }

    /// Releases hub map memory (call after all connection workers have exited).
    pub fn deinit(self: *VoiceHub, gpa: Allocator) void {
        var it = self.conns.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        self.conns.deinit(gpa);
    }
};

fn shutdownSocket(fd: std.posix.fd_t) void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        _ = std.posix.system.shutdown(fd, std.posix.SHUT.RDWR);
    }
}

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

    var active_conn: ActiveVoiceConn = .{
        .io = d.io,
        .client_fd = client_fd,
        .ws = &ws,
    };
    try d.voice_hub.register(d.gpa, d.io, sid_copy, &active_conn);
    defer {
        active_conn.closed.store(true, .release);
        d.voice_hub.unregister(d.gpa, d.io, sid_copy, &active_conn);
    }

    var backend_ctx: DaemonVoiceBackend = .{
        .daemon = d,
        .sid = sid_copy,
    };
    defer backend_ctx.deinit();
    var sink_ctx: WsHostSink = .{
        .gpa = d.gpa,
        .conn = &active_conn,
        .backend = &backend_ctx,
        .playback = .{ .io = d.io },
    };
    var sess_opt: ?*voice.VoiceSession = null;
    var start_rejected = false;
    defer {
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

    while (!active_conn.closed.load(.acquire) and !d.stop_flag.load(.acquire)) {
        const msg = ws.readSmallMessage() catch |err| switch (err) {
            error.ConnectionClose, error.EndOfStream, error.ReadFailed => break,
            error.MessageOversize => {
                _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"message_too_large\",\"message\":\"WebSocket frame exceeds buffer limit\"}");
                continue;
            },
            error.UnexpectedOpCode, error.MissingMaskBit => break,
        };

        switch (msg.opcode) {
            .ping => active_conn.sendPong(msg.data),
            .binary => {
                if (sess_opt == null) {
                    if (start_rejected) continue;
                    sess_opt = startSession(d, &backend_ctx, &sink_ctx, .{}) catch {
                        _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"init_failed\",\"message\":\"failed to start voice session\"}");
                        break;
                    };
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
                    var ts = voice_ts.parseFromControlObject(d.gpa, obj, false) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.BadTurnSettings => {
                            if (sess_opt == null) start_rejected = true;
                            _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"bad_turn_settings\",\"message\":\"invalid turn settings\"}");
                            continue;
                        },
                    };
                    if (ts.reasoning_effort == null) {
                        if (cm.thinking) |th| {
                            if (th.len > 0 and voice_ts.isValidReasoningEffort(th)) {
                                ts.reasoning_effort = try d.gpa.dupe(u8, th);
                            }
                        }
                    }
                    start_rejected = false;
                    backend_ctx.replaceTurnSettings(ts);
                    if (sess_opt == null) {
                        sess_opt = startSession(d, &backend_ctx, &sink_ctx, cm) catch {
                            _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"init_failed\",\"message\":\"failed to start voice session\"}");
                            break;
                        };
                    } else if (sess_opt) |s| {
                        applyStartUpdates(s, cm);
                        _ = s.warmSync();
                    }
                } else if (std.mem.eql(u8, cm.type, "turn_settings")) {
                    const ts = voice_ts.parseFromControlObject(d.gpa, obj, true) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.BadTurnSettings => {
                            _ = active_conn.sendText("{\"type\":\"error\",\"code\":\"bad_turn_settings\",\"message\":\"invalid turn settings\"}");
                            continue;
                        },
                    };
                    backend_ctx.replaceTurnSettings(ts);
                    if (sess_opt) |s| {
                        s.setThinking("");
                        sink_ctx.sendReadyFrame(null);
                    }
                } else if (std.mem.eql(u8, cm.type, "talk")) {
                    if (sess_opt == null) {
                        if (start_rejected) continue;
                        sess_opt = startSession(d, &backend_ctx, &sink_ctx, .{ .hands_free = false }) catch break;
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

fn startSession(
    d: *daemon_mod.Daemon,
    backend_ctx: *DaemonVoiceBackend,
    sink_ctx: *WsHostSink,
    cm: voice_ts.ControlMsg,
) (Allocator.Error || error{ThreadSpawnFailed})!*voice.VoiceSession {
    const sess = try d.gpa.create(voice.VoiceSession);
    errdefer d.gpa.destroy(sess);

    const lang = if (cm.lang) |l| (if (l.len > 0) l else "fr") else "fr";
    const vname = if (cm.voice) |v| (if (v.len > 0) v else voice.voices.default_voice) else voice.voices.default_voice;
    const hf = cm.hands_free orelse true;
    const approvals = sanitizeApprovals(cm.approvals);

    sess.* = try voice.VoiceSession.init(
        d.gpa,
        d.io,
        .{
            .voice = vname,
            .lang = lang,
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
    if (outcome != .insufficient_memory) {
        sess.emitEvent(.{ .state = .idle });
    }
    return sess;
}

fn applyStartUpdates(sess: *voice.VoiceSession, cm: voice_ts.ControlMsg) void {
    if (cm.lang) |l| if (l.len > 0) sess.setLang(l);
    if (cm.voice) |v| if (v.len > 0) sess.setVoice(v);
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
    voice_mu: std.Io.Mutex = .init,
    last_voice_buf: [64]u8 = @splat(0),
    last_voice_len: usize = 0,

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

    fn sendReadyFrame(self: *@This(), voice_override: ?[]const u8) void {
        var vbuf: [64]u8 = undefined;
        self.voice_mu.lockUncancelable(self.conn.io);
        if (voice_override) |v| {
            const n = @min(v.len, self.last_voice_buf.len);
            @memcpy(self.last_voice_buf[0..n], v[0..n]);
            self.last_voice_len = n;
        }
        const vlen = self.last_voice_len;
        if (vlen > 0) @memcpy(vbuf[0..vlen], self.last_voice_buf[0..vlen]);
        self.voice_mu.unlock(self.conn.io);
        const eff_voice: []const u8 = if (vlen > 0) vbuf[0..vlen] else voice.voices.default_voice;

        var stack_buf: [2048]u8 = undefined;
        var bfa = std.heap.BufferFirstAllocator.init(&stack_buf, self.gpa);
        const a = bfa.allocator();
        var snap = self.backend.snapshotTurnSettings(a) catch return;
        defer snap.deinit(a);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        voice_ts.appendReadyFrameJson(self.backend.daemon, a, &out, self.backend.sid, eff_voice, &snap) catch return;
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
                self.sendReadyFrame(r.voice);
            },
            .state => |st| {
                if (st == .transcribing or st == .thinking) self.playback.beginTurn();
                out.print(a, "{{\"type\":\"state\",\"state\":\"{s}\"}}", .{st.wireName()}) catch return;
                _ = self.conn.sendText(out.items);
            },
            .heard => |h| {
                out.appendSlice(a, "{\"type\":\"heard\",\"text\":") catch return;
                protocol.appendJsonString(a, &out, h.text) catch return;
                out.print(a, ",\"final\":{}}}", .{h.final}) catch return;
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
                out.append(a, '}') catch return;
                _ = self.conn.sendText(out.items);
            },
            // Do NOT send assistant text/reasoning/tools/usage twice: `/sessions/:id/run/events` carries them (`#77`).
            .assistant_delta, .assistant_reasoning, .assistant_tool, .assistant_usage, .jev_status, .metrics => {},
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

const DirectTtsStream = struct {
    gpa: Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    closed: std.atomic.Value(bool) = .init(false),

    fn open(
        gpa: Allocator,
        io: std.Io,
        base_url: []const u8,
        voice_name: []const u8,
        lang: []const u8,
        speed: f32,
        style: ?voice.splitter.VoiceStyle,
    ) ?*@This() {
        if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return null;
        const hp = protocol.parseHostPort(base_url) catch return null;
        const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return null;
        const stream = addr.connect(io, .{ .mode = .stream }) catch return null;
        const fd = stream.socket.handle;

        var req_buf: [512]u8 = undefined;
        const req_head = if (style) |st|
            std.mem.print(
                &req_buf,
                "POST /v1/audio/speech/stream?voice={s}&lang={s}&speed={d:.2}&style={s} HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: neutrino-tts-stream\r\nConnection: Upgrade\r\n\r\n",
                .{ voice_name, lang, speed, st.asStr(), hp.host, hp.port },
            ) catch {
                stream.close(io);
                return null;
            }
        else
            std.mem.print(
                &req_buf,
                "POST /v1/audio/speech/stream?voice={s}&lang={s}&speed={d:.2} HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: neutrino-tts-stream\r\nConnection: Upgrade\r\n\r\n",
                .{ voice_name, lang, speed, hp.host, hp.port },
            ) catch {
                stream.close(io);
                return null;
            };
        if (!protocol.wire.writeAllRawFd(fd, req_head)) {
            stream.close(io);
            return null;
        }

        var hdr_buf: [1024]u8 = undefined;
        var hlen: usize = 0;
        while (hlen < hdr_buf.len) {
            var b: [1]u8 = undefined;
            const rc = std.posix.system.read(fd, &b, 1);
            const err = std.posix.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS or rc == 0) {
                stream.close(io);
                return null;
            }
            hdr_buf[hlen] = b[0];
            hlen += 1;
            if (hlen >= 4 and std.mem.eql(u8, hdr_buf[hlen - 4 .. hlen], "\r\n\r\n")) break;
        }
        const status = protocol.wire.parseHttpStatus(hdr_buf[0..hlen]) orelse {
            stream.close(io);
            return null;
        };
        if (status != 101) {
            stream.close(io);
            return null;
        }

        const handle = gpa.create(@This()) catch {
            stream.close(io);
            return null;
        };
        handle.* = .{ .gpa = gpa, .io = io, .stream = stream };
        return handle;
    }

    fn asStream(self: *@This()) voice.backend.TtsStream {
        return .{
            .ctx = self,
            .sendTextFn = sendText,
            .sendFinishFn = sendFinish,
            .readFrameFn = readFrame,
            .abortFn = abort,
            .closeFn = close,
        };
    }

    fn sendText(raw: *anyopaque, text: []const u8, src_end: u32) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.closed.load(.acquire) or text.len == 0) return false;
        var hdr: [9]u8 = undefined;
        hdr[0] = 0x01;
        std.mem.writeInt(u32, hdr[1..5], @intCast(text.len), .little);
        std.mem.writeInt(u32, hdr[5..9], src_end, .little);
        const fd = self.stream.socket.handle;
        return protocol.wire.writeAllRawFd(fd, &hdr) and protocol.wire.writeAllRawFd(fd, text);
    }

    fn sendFinish(raw: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.closed.load(.acquire)) return false;
        var hdr: [9]u8 = undefined;
        hdr[0] = 0x02;
        std.mem.writeInt(u32, hdr[1..5], 0, .little);
        std.mem.writeInt(u32, hdr[5..9], 0, .little);
        return protocol.wire.writeAllRawFd(self.stream.socket.handle, &hdr);
    }

    fn readFrame(raw: *anyopaque, gpa: Allocator, scratch: *std.ArrayList(u8)) ?voice.backend.TtsFrame {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.closed.load(.acquire)) return null;
        const fd = self.stream.socket.handle;
        var hdr: [9]u8 = undefined;
        if (!protocol.wire.readExactRawFd(fd, &hdr)) return null;
        const tag = hdr[0];
        const len = std.mem.readInt(u32, hdr[1..5], .little);
        const spoken_src_end = std.mem.readInt(u32, hdr[5..9], .little);
        if (len > (4 << 20)) return null;
        scratch.clearRetainingCapacity();
        if (len > 0) {
            scratch.resize(gpa, len) catch return null;
            if (!protocol.wire.readExactRawFd(fd, scratch.items)) return null;
        }
        return .{ .tag = tag, .spoken_src_end = spoken_src_end, .payload = scratch.items };
    }

    fn abort(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (!self.closed.swap(true, .acq_rel)) {
            shutdownSocket(self.stream.socket.handle);
        }
    }

    fn close(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        abort(raw);
        self.stream.close(self.io);
        self.gpa.destroy(self);
    }
};

const DaemonVoiceBackend = struct {
    daemon: *daemon_mod.Daemon,
    sid: []const u8,
    settings_mu: std.Io.Mutex = .init,
    turn_settings: voice_ts.TurnSettings = .{},

    fn deinit(self: *@This()) void {
        self.settings_mu.lockUncancelable(self.daemon.io);
        self.turn_settings.deinit(self.daemon.gpa);
        self.settings_mu.unlock(self.daemon.io);
    }

    fn replaceTurnSettings(self: *@This(), next: voice_ts.TurnSettings) void {
        self.settings_mu.lockUncancelable(self.daemon.io);
        var old = self.turn_settings;
        self.turn_settings = next;
        self.settings_mu.unlock(self.daemon.io);
        old.deinit(self.daemon.gpa);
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
        }, .{}) catch return .failed;
        defer gpa.free(body);

        var resp = llm.proxy.proxyJsonEndpoint(
            self.daemon.io,
            self.daemon.config.neutrino_url,
            gpa,
            "POST",
            "/v1/audio/warm",
            body,
            64 * 1024,
        ) catch return .failed;
        defer resp.deinit(gpa);

        if (resp.status == 507 or ((resp.status == 503 or resp.status == 500) and
            (std.mem.find(u8, resp.body, "memory") != null or std.mem.find(u8, resp.body, "vram") != null or std.mem.find(u8, resp.body, "OOM") != null)))
        {
            return .insufficient_memory;
        }
        return if (resp.status >= 200 and resp.status < 300) .ready else .failed;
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
        const h = DirectTtsStream.open(gpa, self.daemon.io, self.daemon.config.neutrino_url, voice_name, lang, speed, style) orelse return null;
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

        const tap = try voice_ts.VoiceTap.create(gpa, d.io, cb);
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

        const turn_req: protocol.TurnRequest = .{
            .content = params.content,
            .note = eff_note,
            .branch = ts.branch,
            .images = params.images,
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
