//! Headless `tau-assistant` entrypoints (`--once` one-shot and `--bench-text`/`--bench-wav`
//! TTFA latency benchmark) plus daemon session creation helper (`#76`).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const http = @import("http");
const voice_mod = @import("voice");
const audio = @import("devices").audio;
const app_mod = @import("root.zig");

const Allocator = std.mem.Allocator;
const VoiceApp = app_mod.VoiceApp;
const VoiceOptions = app_mod.VoiceOptions;

/// Headless one-shot mode (`tau-assistant --once`): records until Enter, transcribes,
/// streams reply to speakers, prints transcript to stdout, and exits.
pub fn runOnce(gpa: Allocator, io: std.Io, opts: VoiceOptions, sid: []u8) u8 {
    const app = VoiceApp.create(gpa, io, opts, sid) catch {
        gpa.free(sid);
        return 1;
    };
    defer app.destroy();
    app.startSession() catch return 1;

    writeErr("tau voice --once: recording... press Enter to send\n");
    app.startRecording();
    if (!app.ptt_mic_open.load(.acquire)) return 1;

    var buf: [16]u8 = undefined;
    readStdinOnce(&buf);
    app.stopRecordingAndSubmit();
    app.session.waitIdle(120_000);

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

/// Reproducible headless TTFA benchmark (`--bench-text` / `--bench-wav`):
/// executes the exact shared `voice.VoiceSession` pipeline and prints a structured
/// hop-by-hop latency breakdown to stdout.
pub fn runBench(gpa: Allocator, io: std.Io, opts: VoiceOptions, sid: []u8) u8 {
    const app = VoiceApp.create(gpa, io, opts, sid) catch {
        gpa.free(sid);
        return 1;
    };
    defer app.destroy();
    app.startSession() catch return 1;
    app.triggerTtsWarmAsync();

    if (opts.bench_wav) |wav_path| {
        const wav = std.Io.Dir.cwd().readFileAlloc(io, wav_path, gpa, .limited(32 << 20)) catch {
            writeErr("tau voice --bench-wav: failed reading WAV file\n");
            return 1;
        };
        defer gpa.free(wav);
        const dur_ms: u64 = if (wav.len > 44) ((wav.len - 44) / 2) * 1000 / voice_mod.dsp.capture_sample_rate else 0;
        app.session.submitWav(wav, dur_ms);
    } else if (opts.bench_text) |txt| {
        app.session.submitText(txt, null, null);
    }

    app.session.waitIdle(120_000);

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
