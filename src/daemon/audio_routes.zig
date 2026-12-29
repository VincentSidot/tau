//! Audio proxy routes (`/v1/audio/transcriptions`, `/v1/audio/decide`,
//! `/v1/audio/speech`, `/v1/audio/speech/stream`, `/v1/audio/warm`)
//! extracted from `src/daemon/routes.zig`.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const voice = @import("voice");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");

const log = std.log.scoped(.routes);
const Allocator = std.mem.Allocator;

const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};

const pcm_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "audio/pcm" },
};

const wav_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "audio/wav" },
};

/// Proxies `POST /v1/audio/transcriptions` to upstream `neutrino-serve`.
pub fn handleAudioTranscriptions(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const raw_ct = req.head.content_type orelse "audio/wav";
    const ct = try d.gpa.dupe(u8, raw_ct);
    defer d.gpa.free(ct);
    const q_copy = try d.gpa.dupe(u8, query);
    defer d.gpa.free(q_copy);

    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "audio upload exceeds 32 MiB limit");
        return;
    };
    defer d.gpa.free(body);

    const raw_json = d.http_llm.proxyAudioTranscriptions(d.gpa, body, ct, q_copy) catch |err| {
        try respondAudioError(d.gpa, req, err);
        return;
    };
    defer d.gpa.free(raw_json);
    try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
}

/// Proxies `POST /v1/audio/decide` (Jev EOU / barge-in / mood) to `neutrino-serve`.
pub fn handleAudioDecide(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const raw_ct = req.head.content_type orelse "audio/wav";
    const ct = try d.gpa.dupe(u8, raw_ct);
    defer d.gpa.free(ct);
    const q_copy = try d.gpa.dupe(u8, query);
    defer d.gpa.free(q_copy);

    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "audio decide upload exceeds 32 MiB limit");
        return;
    };
    defer d.gpa.free(body);

    const raw_json = d.http_llm.proxyAudioDecide(d.gpa, body, ct, q_copy) catch |err| {
        try respondAudioError(d.gpa, req, err);
        return;
    };
    defer d.gpa.free(raw_json);
    try req.respond(raw_json, .{ .status = .ok, .extra_headers = &json_headers });
}

/// Proxies streaming chunked TTS `POST /v1/audio/speech` to `neutrino-serve`,
/// optionally applying the shared post-TTS audio effect (`#126`).
pub fn handleAudioSpeech(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "speech request body too large");
        return;
    };
    defer d.gpa.free(body);

    const parsed_req = try parseSpeechEffectAndStrip(d.gpa, body);
    defer if (parsed_req.owned_upstream) |buf| d.gpa.free(buf);
    const upstream_body = parsed_req.owned_upstream orelse body;
    const effect = parsed_req.effect;

    const is_wav = std.mem.find(u8, upstream_body, "\"wav\"") != null and std.mem.find(u8, upstream_body, "\"pcm\"") == null;
    const hdrs: []const std.http.Header = if (is_wav) &wav_headers else &pcm_headers;

    if (effect == .robot and is_wav) {
        try handleAudioSpeechRobotWav(d, req, upstream_body);
        return;
    }

    var stream_buf: [8192]u8 = undefined;
    var bw = try req.respondStreaming(&stream_buf, .{
        .respond_options = .{
            .status = .ok,
            .extra_headers = hdrs,
        },
    });

    const StreamRelay = struct {
        bw: *std.http.BodyWriter,
        effect: voice.robot.VoiceEffect,
        robot_fx: voice.robot.RobotFilter = .{},
        emitted: bool = false,
        failed: bool = false,

        fn writeChunk(self: *@This(), data: []const u8) bool {
            self.bw.writer.writeAll(data) catch {
                self.failed = true;
                return false;
            };
            self.bw.writer.flush() catch {
                self.failed = true;
                return false;
            };
            self.bw.flush() catch {
                self.failed = true;
                return false;
            };
            return true;
        }

        fn onChunk(ctx: *anyopaque, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.failed or bytes.len == 0) return !self.failed;
            if (self.effect == .none) return self.writeChunk(bytes);

            var out_buf: [4096]u8 = undefined;
            var pos: usize = 0;
            while (pos < bytes.len) {
                const n_in = @min(bytes.len - pos, out_buf.len - 2);
                const n_out = self.robot_fx.processPcm16LeBytes(bytes[pos .. pos + n_in], &out_buf);
                pos += n_in;
                if (n_out > 0) {
                    self.emitted = true;
                    if (!self.writeChunk(out_buf[0..n_out])) return false;
                }
            }
            return true;
        }
    };
    var relay: StreamRelay = .{ .bw = &bw, .effect = effect };
    d.http_llm.proxyAudioSpeechStream(upstream_body, .{ .ctx = &relay, .onChunkFn = StreamRelay.onChunk }) catch |err| switch (err) {
        error.Cancelled => {
            req.head.keep_alive = false;
            return;
        },
        else => {
            req.head.keep_alive = false;
            return;
        },
    };
    if (!relay.failed and effect == .robot and relay.emitted) {
        var tail_buf: [voice.robot.tail_bytes]u8 = undefined;
        const tn = relay.robot_fx.flushTailPcm16LeBytes(&tail_buf);
        _ = relay.writeChunk(tail_buf[0..tn]);
    }
    if (!relay.failed) {
        bw.end() catch |err| {
            log.warn("failed ending audio speech relay: {t}", .{err});
        };
    }
}

const ParsedSpeechEffect = struct {
    effect: voice.robot.VoiceEffect = .none,
    owned_upstream: ?[]u8 = null,
};

fn parseSpeechEffectAndStrip(gpa: Allocator, body: []const u8) Allocator.Error!ParsedSpeechEffect {
    if (std.mem.find(u8, body, "\"effect\"") == null) return .{};
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch return .{};
    defer parsed.deinit();
    if (parsed.value != .object) return .{};
    const obj = &parsed.value.object;
    const eff: voice.robot.VoiceEffect = if (obj.get("effect")) |ev|
        (if (ev == .string) voice.robot.VoiceEffect.parse(ev.string) else .none)
    else
        return .{};
    _ = obj.swapRemove("effect");
    const stripped = try std.json.Stringify.valueAlloc(gpa, parsed.value, .{});
    return .{ .effect = eff, .owned_upstream = stripped };
}

fn handleAudioSpeechRobotWav(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    upstream_body: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const Collect = struct {
        gpa: Allocator,
        buf: std.ArrayList(u8) = .empty,
        oom: bool = false,

        fn onChunk(ctx: *anyopaque, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.buf.items.len + bytes.len > (64 << 20)) return false;
            self.buf.appendSlice(self.gpa, bytes) catch {
                self.oom = true;
                return false;
            };
            return true;
        }
    };
    var col: Collect = .{ .gpa = d.gpa };
    defer col.buf.deinit(d.gpa);
    d.http_llm.proxyAudioSpeechStream(upstream_body, .{ .ctx = &col, .onChunkFn = Collect.onChunk }) catch |err| {
        if (col.oom) return error.OutOfMemory;
        try respondAudioError(d.gpa, req, err);
        return;
    };
    if (col.oom) return error.OutOfMemory;

    const raw = col.buf.items;
    if (raw.len >= 44 and std.mem.eql(u8, raw[0..4], "RIFF") and std.mem.eql(u8, raw[8..12], "WAVE")) {
        const pcm_in = raw[44..];
        const out_pcm_len = (pcm_in.len / 2) * 2 + (if (pcm_in.len >= 2) voice.robot.tail_bytes else 0);
        const wav_out = try d.gpa.alloc(u8, 44 + out_pcm_len);
        defer d.gpa.free(wav_out);
        @memcpy(wav_out[0..44], raw[0..44]);
        std.mem.writeInt(u32, wav_out[4..8], @intCast(36 + out_pcm_len), .little);
        std.mem.writeInt(u32, wav_out[40..44], @intCast(out_pcm_len), .little);

        var fx: voice.robot.RobotFilter = .{};
        const n_body = fx.processPcm16LeBytes(pcm_in, wav_out[44..]);
        if (pcm_in.len >= 2) {
            _ = fx.flushTailPcm16LeBytes(wav_out[44 + n_body ..]);
        }
        try req.respond(wav_out, .{ .status = .ok, .extra_headers = &wav_headers });
        return;
    }
    try req.respond(raw, .{ .status = .ok, .extra_headers = &wav_headers });
}

/// Proxies `POST /v1/audio/warm` to pre-load VoXtream3 voice caches.
pub fn handleAudioWarm(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "warm request body too large");
        return;
    };
    defer d.gpa.free(body);
    _ = d.http_llm.proxyAudioWarm(body);
    try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
}

/// Transparent full-duplex TCP tunnel for upgraded `POST /v1/audio/speech/stream` (`#80`).
pub fn handleAudioSpeechStreamUpgrade(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    query: []const u8,
    client_fd: std.posix.fd_t,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) {
        try routes.respondError(d.gpa, req, .not_implemented, "speech stream upgrade requires POSIX");
        return;
    }
    const hp = protocol.parseHostPort(d.http_llm.base_url) catch {
        try routes.respondError(d.gpa, req, .bad_gateway, "invalid upstream neutrino URL");
        return;
    };
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch {
        try routes.respondError(d.gpa, req, .bad_gateway, "invalid upstream neutrino address");
        return;
    };
    const upstream = addr.connect(d.io, .{ .mode = .stream }) catch {
        try routes.respondError(d.gpa, req, .bad_gateway, "cannot connect to upstream neutrino-serve");
        return;
    };
    defer upstream.close(d.io);
    const up_fd = upstream.socket.handle;

    var req_buf: [512]u8 = undefined;
    const up_req = if (query.len > 0)
        std.mem.print(
            &req_buf,
            "POST /v1/audio/speech/stream?{s} HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: neutrino-tts-stream\r\nConnection: Upgrade\r\n\r\n",
            .{ query, hp.host, hp.port },
        ) catch return
    else
        std.mem.print(
            &req_buf,
            "POST /v1/audio/speech/stream HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: neutrino-tts-stream\r\nConnection: Upgrade\r\n\r\n",
            .{ hp.host, hp.port },
        ) catch return;

    if (!protocol.wire.writeAllRawFd(up_fd, up_req)) {
        try routes.respondError(d.gpa, req, .bad_gateway, "failed writing upgrade request to neutrino-serve");
        return;
    }

    var resp_hdr: [1024]u8 = undefined;
    var rlen: usize = 0;
    while (rlen < resp_hdr.len) {
        var b: [1]u8 = undefined;
        const rc = std.posix.system.read(up_fd, &b, 1);
        const err = std.posix.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS or rc == 0) {
            try routes.respondError(d.gpa, req, .bad_gateway, "upstream closed during speech stream upgrade");
            return;
        }
        resp_hdr[rlen] = b[0];
        rlen += 1;
        if (rlen >= 4 and std.mem.eql(u8, resp_hdr[rlen - 4 .. rlen], "\r\n\r\n")) break;
    }
    const hdr_slice = resp_hdr[0..rlen];
    if (std.mem.find(u8, hdr_slice, " 101 ") == null) {
        try routes.respondError(d.gpa, req, .bad_gateway, "upstream rejected speech stream upgrade");
        return;
    }

    req.head.keep_alive = false;
    if (!protocol.wire.writeAllRawFd(client_fd, hdr_slice)) return;

    const PumpCtx = struct {
        src_fd: std.posix.fd_t,
        dst_fd: std.posix.fd_t,

        fn run(ctx: @This()) void {
            var buf: [4096]u8 = undefined;
            while (true) {
                const rc = std.posix.system.read(ctx.src_fd, &buf, buf.len);
                const err = std.posix.errno(rc);
                if (err == .INTR) continue;
                if (err != .SUCCESS or rc == 0) break;
                const n: usize = @intCast(rc);
                if (!protocol.wire.writeAllRawFd(ctx.dst_fd, buf[0..n])) break;
            }
            _ = std.posix.system.shutdown(ctx.dst_fd, std.posix.SHUT.WR);
        }
    };

    const up_thread = std.Thread.spawn(.{}, PumpCtx.run, .{PumpCtx{ .src_fd = client_fd, .dst_fd = up_fd }}) catch return;
    defer {
        _ = std.posix.system.shutdown(client_fd, std.posix.SHUT.RD);
        _ = std.posix.system.shutdown(up_fd, std.posix.SHUT.RDWR);
        up_thread.join();
    }
    PumpCtx.run(.{ .src_fd = up_fd, .dst_fd = client_fd });
}

fn respondAudioError(
    gpa: Allocator,
    req: *std.http.Server.Request,
    err: anytype,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ConnectionFailed => try routes.respondError(gpa, req, .bad_gateway, "cannot connect to upstream neutrino-serve"),
        else => try routes.respondError(gpa, req, .bad_gateway, "upstream neutrino /v1/audio request failed"),
    }
}

const UpstreamAuxJson = struct {
    vision_vram_mib: u64 = 0,
    stt_vram_mib: u64 = 0,
    tts_vram_mib: u64 = 0,
    jev_vram_mib: u64 = 0,
    img_vram_mib: u64 = 0,
    vram_mib: u64 = 0,
    pinned_mib: u64 = 0,
};

const UpstreamHealthJson = struct {
    model: []const u8 = "",
    max_ctx: u64 = 0,
    active_slots: u32 = 0,
    max_slots: u32 = 0,
    queued_requests: u32 = 0,
    kv_used_tokens: u64 = 0,
    kv_total_tokens: u64 = 0,
    shared_prefix_pages: u64 = 0,
    aggregate_decode_tps: f64 = 0.0,
    aggregate_prefill_tps: f64 = 0.0,
    vram_used_mib: u64 = 0,
    vram_total_mib: u64 = 0,
    vram_ceiling_mib: u64 = 0,
    moe_vram_mib: u64 = 0,
    moe_host_mib: u64 = 0,
    moe_resident_pct: f64 = 0.0,
    moe_hit_rate: f64 = 0.0,
    moe_policy: []const u8 = "",
    kv_vram_mib: u64 = 0,
    kv_host_mib: u64 = 0,
    ram_used_mib: u64 = 0,
    ram_total_mib: u64 = 0,
    aux: UpstreamAuxJson = .{},
};

/// Handles `GET /llm/telemetry`: aggregates live `neutrino-serve` loaded model,
/// max context, GPU throughput, atomic VRAM & Host RAM breakdown, and
/// `tau daemon`'s running background sub-agent count.
pub fn handleLlmTelemetry(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const running_tasks = d.engine.tasks.runningCount();
    var h: UpstreamHealthJson = .{};
    var upstream_ok = false;
    var model_buf: [128]u8 = undefined;
    var model_len: usize = 0;
    var policy_buf: [32]u8 = undefined;
    var policy_len: usize = 0;

    if (d.http_llm.proxyHealth(d.gpa)) |raw| {
        defer d.gpa.free(raw);
        if (std.json.parseFromSlice(UpstreamHealthJson, d.gpa, raw, .{ .ignore_unknown_fields = true })) |parsed| {
            defer parsed.deinit();
            h = parsed.value;
            if (h.model.len > 0) {
                model_len = @min(h.model.len, model_buf.len);
                @memcpy(model_buf[0..model_len], h.model[0..model_len]);
            }
            if (h.moe_policy.len > 0) {
                policy_len = @min(h.moe_policy.len, policy_buf.len);
                @memcpy(policy_buf[0..policy_len], h.moe_policy[0..policy_len]);
            }
            upstream_ok = true;
        } else |err| {
            log.debug("llm telemetry health JSON parse failed: {t}", .{err});
        }
    } else |err| {
        log.debug("llm telemetry upstream health probe failed: {t}", .{err});
    }

    if (model_len > 0) d.setActiveModel(model_buf[0..model_len]);
    var cached_model_buf: [128]u8 = undefined;
    const active_model = if (model_len > 0)
        model_buf[0..model_len]
    else if (d.activeModelSlice(&cached_model_buf)) |cm|
        cm
    else if (upstream_ok)
        "none"
    else
        d.config.default_model;
    const active_policy = if (policy_len > 0) policy_buf[0..policy_len] else "static";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(d.gpa);
    try out.appendSlice(d.gpa, "{\"ok\":");
    try out.appendSlice(d.gpa, if (upstream_ok) "true" else "false");
    try out.appendSlice(d.gpa, ",\"model\":");
    try protocol.appendJsonString(d.gpa, &out, active_model);
    try out.appendSlice(d.gpa, ",\"moe_policy\":");
    try protocol.appendJsonString(d.gpa, &out, active_policy);
    try out.print(
        d.gpa,
        ",\"max_ctx\":{d},\"kv_used_tokens\":{d},\"kv_total_tokens\":{d},\"shared_prefix_pages\":{d}," ++
            "\"active_slots\":{d},\"max_slots\":{d},\"queued_requests\":{d}," ++
            "\"running_tasks\":{d},\"decode_tps\":{d:.2},\"prefill_tps\":{d:.1}," ++
            "\"vram_used_mib\":{d},\"vram_total_mib\":{d},\"vram_ceiling_mib\":{d}," ++
            "\"moe_vram_mib\":{d},\"moe_host_mib\":{d},\"moe_resident_pct\":{d:.1},\"moe_hit_rate\":{d:.4}," ++
            "\"kv_vram_mib\":{d},\"kv_host_mib\":{d}," ++
            "\"vis_vram_mib\":{d},\"stt_vram_mib\":{d},\"tts_vram_mib\":{d}," ++
            "\"jev_vram_mib\":{d},\"img_vram_mib\":{d}," ++
            "\"aux_vram_mib\":{d},\"aux_pinned_mib\":{d}," ++
            "\"ram_used_mib\":{d},\"ram_total_mib\":{d}",
        .{
            h.max_ctx,
            h.kv_used_tokens,
            h.kv_total_tokens,
            h.shared_prefix_pages,
            h.active_slots,
            h.max_slots,
            h.queued_requests,
            running_tasks,
            h.aggregate_decode_tps,
            h.aggregate_prefill_tps,
            h.vram_used_mib,
            h.vram_total_mib,
            h.vram_ceiling_mib,
            h.moe_vram_mib,
            h.moe_host_mib,
            h.moe_resident_pct,
            h.moe_hit_rate,
            h.kv_vram_mib,
            h.kv_host_mib,
            h.aux.vision_vram_mib,
            h.aux.stt_vram_mib,
            h.aux.tts_vram_mib,
            h.aux.jev_vram_mib,
            h.aux.img_vram_mib,
            h.aux.vram_mib,
            h.aux.pinned_mib,
            h.ram_used_mib,
            h.ram_total_mib,
        },
    );
    const active_voice = try d.voice_hub.listActiveAlloc(d.gpa, d.io);
    defer {
        for (active_voice) |s| d.gpa.free(s);
        d.gpa.free(active_voice);
    }
    try out.appendSlice(d.gpa, ",\"voice\":[");
    for (active_voice, 0..) |sid, i| {
        if (i > 0) try out.append(d.gpa, ',');
        try protocol.appendJsonString(d.gpa, &out, sid);
    }
    try out.appendSlice(d.gpa, "]}\n");
    try req.respond(out.items, .{ .status = .ok, .extra_headers = &json_headers });
}

/// Proxies `GET /v1/capabilities` from upstream `neutrino-serve` (`tau#12`).
pub fn handleCapabilities(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const raw = d.http_llm.proxyCapabilities(d.gpa) catch {
        try req.respond("{\"image\":{\"enabled\":false,\"models\":[]},\"audio\":{\"stt\":false,\"tts\":false,\"jev\":false},\"vision\":{\"vqa_score\":false}}\n", .{
            .status = .ok,
            .extra_headers = &json_headers,
        });
        return;
    };
    defer d.gpa.free(raw);
    try req.respond(raw, .{ .status = .ok, .extra_headers = &json_headers });
}
