//! Headless `tau voice` entrypoints (`--once` one-shot and `--bench-text`/`--bench-wav`
//! TTFA latency benchmark) plus daemon HTTP helpers extracted from `src/voice/root.zig`.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const http = @import("http");
const audio = @import("audio.zig");
const tts_worker = @import("tts_worker.zig");
const turn = @import("turn.zig");
const voice = @import("root.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;
const VoiceApp = voice.VoiceApp;
const VoiceOptions = voice.VoiceOptions;

/// Headless one-shot mode (`tau voice --once`): records until Enter, transcribes,
/// streams reply to speakers, prints transcript to stdout, and exits.
pub fn runOnce(gpa: Allocator, io: std.Io, opts: VoiceOptions, sid: []u8) u8 {
    var app = VoiceApp.init(gpa, io, opts, sid);
    defer app.deinit();

    app.tts_thread = std.Thread.spawn(.{}, tts_worker.ttsWorkerMain, .{&app}) catch return 1;
    writeErr("tau voice --once: recording... press Enter to send\n");
    app.startRecording();
    if (app.recorder == null) return 1;

    var buf: [16]u8 = undefined;
    readStdinOnce(&buf);
    app.stopRecordingAndSubmit();

    if (app.turn_thread) |t| {
        t.join();
        app.turn_thread = null;
    }
    while (true) {
        app.tts_mu.lockUncancelable(io);
        const q_empty = app.tts_queue.isEmpty();
        app.tts_mu.unlock(io);
        app.mu.lockUncancelable(io);
        const idle = (app.state == .idle);
        app.mu.unlock(io);
        if (q_empty and idle) break;
        io.sleep(.fromMilliseconds(25), .awake) catch break;
    }

    app.mu.lockUncancelable(io);
    defer app.mu.unlock(io);
    for (app.items.items) |it| {
        if (it.role == .assistant and it.text.items.len > 0) {
            writeOut(it.text.items);
            writeOut("\n");
        }
    }
    return 0;
}

/// Reproducible headless TTFA benchmark (`--bench-text` / `--bench-wav`, `#78`):
/// executes the exact `VoiceApp` pipeline and prints a structured hop-by-hop latency
/// breakdown to stdout.
pub fn runBench(gpa: Allocator, io: std.Io, opts: VoiceOptions, sid: []u8) u8 {
    var app = VoiceApp.init(gpa, io, opts, sid);
    defer app.deinit();

    app.tts_thread = std.Thread.spawn(.{}, tts_worker.ttsWorkerMain, .{&app}) catch return 1;
    app.triggerTtsWarmAsync();

    var clip: audio.RecordedClip = .{
        .wav = gpa.alloc(u8, 0) catch return 1,
        .duration_ms = 0,
        .has_speech = true,
    };
    var preset_text: ?[]u8 = null;

    if (opts.bench_wav) |wav_path| {
        gpa.free(clip.wav);
        clip.wav = std.Io.Dir.cwd().readFileAlloc(io, wav_path, gpa, .limited(32 << 20)) catch {
            writeErr("tau voice --bench-wav: failed reading WAV file\n");
            return 1;
        };
    } else if (opts.bench_text) |txt| {
        preset_text = gpa.dupe(u8, txt) catch {
            clip.deinit(gpa);
            return 1;
        };
    }

    const new_epoch = app.epoch.fetchAdd(1, .acq_rel) + 1;
    app.turn_cancel.store(false, .release);
    app.mu.lockUncancelable(io);
    app.state = if (preset_text != null) .thinking else .transcribing;
    app.turn_stream_done = false;
    app.heard_mapper.reset();
    app.mu.unlock(io);

    const ctx = gpa.create(turn.TurnCtx) catch {
        clip.deinit(gpa);
        if (preset_text) |pt| gpa.free(pt);
        return 1;
    };
    ctx.* = .{
        .app = &app,
        .clip = clip,
        .preset_text = preset_text,
        .epoch = new_epoch,
    };
    app.turn_thread = std.Thread.spawn(.{}, turn.turnWorkerMain, .{ctx}) catch {
        ctx.clip.deinit(gpa);
        if (ctx.preset_text) |pt| gpa.free(pt);
        gpa.destroy(ctx);
        return 1;
    };

    if (app.turn_thread) |t| {
        t.join();
        app.turn_thread = null;
    }
    while (true) {
        app.tts_mu.lockUncancelable(io);
        const q_empty = app.tts_queue.isEmpty();
        app.tts_mu.unlock(io);
        app.mu.lockUncancelable(io);
        const idle = (app.state == .idle);
        app.mu.unlock(io);
        if (q_empty and idle) break;
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }

    app.mu.lockUncancelable(io);
    defer app.mu.unlock(io);
    var stt_ms: u64 = 0;
    for (app.items.items) |it| {
        if (it.role == .user) {
            if (it.stt_ms) |ms| stt_ms = ms;
        } else if (it.role == .assistant) {
            const ttft = it.ttft_ms orelse 0;
            const first_chunk = it.first_chunk_ms orelse 0;
            const split_wait = if (first_chunk > ttft) first_chunk - ttft else 0;
            const q_wait = it.tts_queue_wait_ms orelse 0;
            const p_spawn = it.player_spawn_ms orelse 0;
            const tts_http = it.tts_http_first_byte_ms orelse 0;
            const ttfa = it.ttfa_ms orelse 0;
            const pct: u64 = if (it.prompt_tokens > 0) @as(u64, it.cached_tokens) * 100 / it.prompt_tokens else 0;
            const audio_ms = (it.pcm_bytes / 2) * 1000 / audio.playback_sample_rate;
            const line = gpa.print(
                "session={s} stt={d}ms ttft={d}ms (kv={d}/{d} {d}%) split_wait={d}ms (chunk0={d}B) q_wait={d}ms player_spawn={d}ms tts_http_fb={d}ms ttfa={d}ms e2e={d}ms audio={d}ms\nreply: {s}\n",
                .{
                    app.session_id,
                    stt_ms,
                    ttft,
                    it.cached_tokens,
                    it.prompt_tokens,
                    pct,
                    split_wait,
                    it.chunk0_bytes,
                    q_wait,
                    p_spawn,
                    tts_http,
                    ttfa,
                    stt_ms + ttfa,
                    audio_ms,
                    it.text.items,
                },
            ) catch return 1;
            defer gpa.free(line);
            writeOut(line);
        }
    }
    return 0;
}

/// Creates a fresh voice session on `tau daemon` and returns its allocated session ID.
pub fn createVoiceSession(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    cwd: []const u8,
    persona: []const u8,
) error{ OutOfMemory, RequestFailed }![]u8 {
    const req: protocol.CreateSessionRequest = .{
        .cwd = cwd,
        .mode = "voice",
        .persona = if (persona.len > 0) persona else null,
    };
    const body = try std.json.Stringify.valueAlloc(gpa, req, .{ .emit_null_optional_fields = false });
    defer gpa.free(body);

    var resp = http.requestJson(gpa, io, endpoint, "POST", "/sessions", body) catch return error.RequestFailed;
    defer resp.deinit(gpa);
    if (resp.status != 200 and resp.status != 201) return error.RequestFailed;

    const parsed = std.json.parseFromSlice(protocol.SessionSummary, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return error.RequestFailed;
    defer parsed.deinit();
    return try gpa.dupe(u8, parsed.value.id);
}

/// Notifies `tau daemon` of an interrupted turn (`POST /cancel`) and optional `PATCH /heard`.
pub fn sendDaemonCancelAndHeard(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    sid: []const u8,
    heard_opt: ?usize,
) void {
    const cancel_path = gpa.print("/sessions/{s}/cancel", .{sid}) catch return;
    defer gpa.free(cancel_path);
    if (http.requestJson(gpa, io, endpoint, "POST", cancel_path, "{}")) |*r_const| {
        var r = r_const.*;
        r.deinit(gpa);
    } else |err| {
        log.warn("voice cancel notify failed: {t}", .{err});
    }

    if (heard_opt) |hb| {
        const heard_path = gpa.print("/sessions/{s}/heard", .{sid}) catch return;
        defer gpa.free(heard_path);
        const hbody = std.json.Stringify.valueAlloc(gpa, protocol.HeardRequest{
            .heard_bytes = hb,
        }, .{ .emit_null_optional_fields = false }) catch return;
        defer gpa.free(hbody);
        if (http.requestJson(gpa, io, endpoint, "PATCH", heard_path, hbody)) |*r_const| {
            var r = r_const.*;
            r.deinit(gpa);
        } else |err| {
            log.warn("voice heard notify failed: {t}", .{err});
        }
    }
}

fn readStdinOnce(buf: []u8) void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        _ = std.posix.system.read(0, buf.ptr, buf.len);
    }
}

/// Writes `msg` directly to `stdout` (`fd 1`).
pub fn writeOut(msg: []const u8) void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        _ = std.posix.system.write(1, msg.ptr, msg.len);
    }
}

/// Writes `msg` directly to `stderr` (`fd 2`).
pub fn writeErr(msg: []const u8) void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        _ = std.posix.system.write(2, msg.ptr, msg.len);
    }
}
