//! Full-duplex hands-free voice controller (semantic EOU + smart barge-in via Jev)
//! extracted from `src/voice/root.zig`.

const std = @import("std");
const http = @import("http");
const audio = @import("audio.zig");
const voice = @import("root.zig");

const log = std.log.scoped(.voice);
const VoiceApp = voice.VoiceApp;

/// Background full-duplex hands-free controller (headset target):
/// - Tier 2: Semantic EOU (`POST /v1/audio/decide?preset=eou`, ~10 ms) on pauses >= 360 ms so
///   mid-thought hesitations ("euh...") stay open while completed turns trigger STT immediately.
/// - Tier 3: Smart barge-in (`POST /v1/audio/decide?preset=barge_in`, ~10 ms) while `tau` is
///   `.speaking` / `.thinking`: ignores brief backchannels ("ouais", "ok", "mmh") and cuts TTS
///   immediately on real interruptions while preserving the opening words for STT.
pub fn handsFreeWorkerMain(app: *VoiceApp) void {
    var eou_checked_voice: u64 = 0;
    var eou_rechecked: bool = false;
    var barge_checked_start: u64 = 0;

    while (!app.quit_flag.load(.acquire)) {
        const enabled = app.hands_free.load(.acquire);
        if (!enabled) {
            app.stopContinuousMic();
            eou_checked_voice = 0;
            eou_rechecked = false;
            barge_checked_start = 0;
            app.io.sleep(.fromMilliseconds(50), .awake) catch break;
            continue;
        }

        const mic = ensureContinuousMic(app) orelse continue;

        if (app.ptt_active.load(.acquire) or app.mic_muted.load(.acquire)) {
            app.io.sleep(.fromMilliseconds(25), .awake) catch break;
            continue;
        }

        const vad = mic.snapshot();
        app.mu.lockUncancelable(app.io);
        const cur_state = app.state;
        const is_hf_rec = app.hf_recording;
        app.mu.unlock(app.io);

        switch (cur_state) {
            .idle => {
                if (vad.in_speech) {
                    app.mu.lockUncancelable(app.io);
                    if (app.state == .idle and !app.ptt_active.load(.acquire) and !app.mic_muted.load(.acquire)) {
                        app.state = .recording;
                        app.hf_recording = true;
                        app.eou_holding = false;
                        app.notice_len = 0;
                    }
                    app.mu.unlock(app.io);
                    eou_checked_voice = 0;
                    eou_rechecked = false;
                }
            },
            .recording => {
                if (is_hf_rec and vad.in_speech) {
                    handleRecordingEou(app, mic, vad, &eou_checked_voice, &eou_rechecked);
                }
            },
            .speaking, .thinking => {
                handleSmartBargeIn(app, mic, vad, &barge_checked_start, &eou_checked_voice, &eou_rechecked);
            },
            .transcribing => {},
        }

        app.io.sleep(.fromMilliseconds(25), .awake) catch break;
    }

    app.stopContinuousMic();
}

fn ensureContinuousMic(app: *VoiceApp) ?*audio.ContinuousMic {
    app.mic_mu.lockUncancelable(app.io);
    if (app.continuous_mic == null) {
        if (audio.ContinuousMic.start(app.gpa, app.io)) |m| {
            app.continuous_mic = m;
        } else |_| {
            app.mic_mu.unlock(app.io);
            app.hands_free.store(false, .release);
            app.mu.lockUncancelable(app.io);
            app.setNoticeLocked("hands-free mic failed");
            app.mu.unlock(app.io);
            return null;
        }
    }
    const mic = app.continuous_mic.?;
    app.mic_mu.unlock(app.io);
    return mic;
}

fn handleRecordingEou(
    app: *VoiceApp,
    mic: *audio.ContinuousMic,
    vad: audio.VadSnapshot,
    eou_checked_voice: *u64,
    eou_rechecked: *bool,
) void {
    if (vad.silence_ms < 200) {
        app.mu.lockUncancelable(app.io);
        app.eou_holding = false;
        app.mu.unlock(app.io);
    }
    var should_commit = false;
    if (vad.speech_ms >= 26_000 or vad.silence_ms >= 1800) {
        should_commit = true;
        app.mu.lockUncancelable(app.io);
        app.setJevStatusLocked("EOU timeout -> send");
        app.mu.unlock(app.io);
    } else if (vad.silence_ms >= 360 and vad.speech_ms >= 220) {
        const first_check = (vad.last_voice_sample != eou_checked_voice.*);
        const second_check = (!eou_rechecked.* and vad.silence_ms >= 1200);
        if (first_check or second_check) {
            if (mic.extractTailDecisionWav(app.gpa, 8000) catch null) |wav| {
                defer app.gpa.free(wav);
                if (http.postAudioDecide(app.gpa, app.io, app.endpoint, "eou", wav)) |dec| {
                    const thresh: f32 = if (second_check) 0.40 else 0.50;
                    var jbuf: [64]u8 = undefined;
                    if (dec.probability >= thresh) {
                        should_commit = true;
                        const jmsg = std.mem.print(&jbuf, "EOU ✓ p={d:.2} ({d:.0}ms)", .{ dec.probability, dec.elapsed_ms }) catch "EOU ✓";
                        app.mu.lockUncancelable(app.io);
                        app.eou_holding = false;
                        app.setJevStatusLocked(jmsg);
                        app.mu.unlock(app.io);
                    } else {
                        const jmsg = std.mem.print(&jbuf, "EOU hold p={d:.2} ({d:.0}ms)", .{ dec.probability, dec.elapsed_ms }) catch "EOU hold";
                        app.mu.lockUncancelable(app.io);
                        if (app.state == .recording and app.hf_recording) {
                            app.eou_holding = true;
                            app.setJevStatusLocked(jmsg);
                        }
                        app.mu.unlock(app.io);
                    }
                    eou_checked_voice.* = vad.last_voice_sample;
                    if (second_check) eou_rechecked.* = true;
                } else |_| {
                    if (vad.silence_ms >= 850) {
                        should_commit = true;
                        app.mu.lockUncancelable(app.io);
                        app.setJevStatusLocked("EOU offline (silence)");
                        app.mu.unlock(app.io);
                    }
                }
            }
        }
    }

    if (should_commit) {
        var clip_opt = mic.takeUtteranceClip(app.gpa) catch null;
        app.mu.lockUncancelable(app.io);
        app.hf_recording = false;
        app.eou_holding = false;
        app.mu.unlock(app.io);
        eou_checked_voice.* = 0;
        eou_rechecked.* = false;

        if (clip_opt) |*clip| {
            if (clip.has_speech and clip.duration_ms >= 150) {
                app.launchTurnWorker(clip.*, null, null, null);
            } else {
                clip.deinit(app.gpa);
                app.mu.lockUncancelable(app.io);
                if (app.state == .recording) app.state = .idle;
                app.mu.unlock(app.io);
            }
        } else {
            app.mu.lockUncancelable(app.io);
            if (app.state == .recording) app.state = .idle;
            app.mu.unlock(app.io);
        }
    }
}

fn handleSmartBargeIn(
    app: *VoiceApp,
    mic: *audio.ContinuousMic,
    vad: audio.VadSnapshot,
    barge_checked_start: *u64,
    eou_checked_voice: *u64,
    eou_rechecked: *bool,
) void {
    if (!vad.in_speech or vad.speech_ms < 260 or vad.utt_start_sample == barge_checked_start.*) return;
    const brief_done = vad.silence_ms >= 160;
    const sustained = vad.speech_ms >= 700;
    if (!brief_done and !sustained) return;

    barge_checked_start.* = vad.utt_start_sample;
    var is_backchannel = false;
    var dec_opt: ?http.AudioDecideResult = null;
    if (vad.speech_ms < 1200) {
        if (mic.extractTailDecisionWav(app.gpa, 4000) catch null) |wav| {
            defer app.gpa.free(wav);
            if (http.postAudioDecide(app.gpa, app.io, app.endpoint, "barge_in", wav)) |dec| {
                dec_opt = dec;
                if (dec.probability >= 0.60) is_backchannel = true;
            } else |err| {
                // Jev unavailable -> treat sustained speech as normal barge-in.
                log.debug("barge_in decide unavailable: {t}", .{err});
            }
        }
    }

    var jbuf: [64]u8 = undefined;
    if (is_backchannel) {
        mic.resetUtterance();
        const jmsg = if (dec_opt) |d|
            std.mem.print(&jbuf, "backchannel ✓ p={d:.2} ({d:.0}ms)", .{ d.probability, d.elapsed_ms }) catch "backchannel ✓"
        else
            "backchannel ✓";
        app.mu.lockUncancelable(app.io);
        app.setJevStatusLocked(jmsg);
        app.mu.unlock(app.io);
    } else {
        app.interruptActive();
        const jmsg = if (dec_opt) |d|
            std.mem.print(&jbuf, "barge-in ✂ p={d:.2} ({d:.0}ms)", .{ d.probability, d.elapsed_ms }) catch "barge-in ✂"
        else
            "barge-in ✂";
        app.mu.lockUncancelable(app.io);
        app.state = .recording;
        app.hf_recording = true;
        app.eou_holding = false;
        app.setJevStatusLocked(jmsg);
        app.mu.unlock(app.io);
        eou_checked_voice.* = 0;
        eou_rechecked.* = false;
    }
}
