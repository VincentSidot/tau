//! Full-duplex hands-free voice controller: Jev semantic EOU (`preset=eou`)
//! and smart barge-in (`preset=barge_in`) operating on `ContinuousRing` frames
//! with zero terminal or PipeWire dependency (`#76`).

const std = @import("std");
const dsp = @import("dsp.zig");
const vad_mod = @import("vad.zig");
const backend_mod = @import("backend.zig");
const barge_words = @import("barge_words.zig");
const session_mod = @import("session.zig");

const log = std.log.scoped(.voice);
const VoiceSession = session_mod.VoiceSession;

/// Mutable cursor state owned by the hands-free EOU / smart barge-in controller.
pub const HandsFreeTracker = struct {
    eou_checked_voice: ?u64 = null,
    eou_rechecked: bool = false,
    barge_utt_start: ?u64 = null,
    barge_last_sustained_ms: u64 = 0,
    barge_brief_checked_voice: ?u64 = null,

    /// Resets all decision cursors (called when hands-free is disabled or reset).
    pub fn reset(self: *HandsFreeTracker) void {
        self.eou_checked_voice = null;
        self.eou_rechecked = false;
        self.barge_utt_start = null;
        self.barge_last_sustained_ms = 0;
        self.barge_brief_checked_voice = null;
    }
};

/// Executes one poll step of the hands-free state machine against `sess.ring`.
/// Safe to invoke either from the background worker loop or synchronously in unit tests.
pub fn tickHandsFree(sess: *VoiceSession, tracker: *HandsFreeTracker) void {
    if (!sess.hands_free.load(.acquire)) {
        tracker.reset();
        return;
    }
    if (sess.ptt_active.load(.acquire) or sess.mic_muted.load(.acquire)) {
        return;
    }

    const vad = sess.snapshotVad();
    sess.mu.lockUncancelable(sess.io);
    const cur_state = sess.state;
    const is_hf_rec = sess.hf_recording;
    sess.mu.unlock(sess.io);

    switch (cur_state) {
        .idle => {
            if (vad.in_speech) {
                var transitioned = false;
                sess.mu.lockUncancelable(sess.io);
                if (sess.state == .idle and !sess.ptt_active.load(.acquire) and !sess.mic_muted.load(.acquire)) {
                    sess.state = .listening;
                    sess.hf_recording = true;
                    sess.eou_holding = false;
                    transitioned = true;
                }
                sess.mu.unlock(sess.io);
                if (transitioned) sess.emitEvent(.{ .state = .listening });
                tracker.eou_checked_voice = null;
                tracker.eou_rechecked = false;
            }
        },
        .listening => {
            if (is_hf_rec and vad.in_speech) {
                handleRecordingEou(sess, vad, tracker);
            }
        },
        .speaking, .thinking => {
            handleSmartBargeIn(sess, vad, tracker);
        },
        .transcribing => {},
    }
}

/// Background worker loop driving `tickHandsFree` every 25 ms until `sess.quit_flag`.
pub fn handsFreeWorkerMain(sess: *VoiceSession) void {
    var tracker: HandsFreeTracker = .{};
    while (!sess.quit_flag.load(.acquire)) {
        if (!sess.hands_free.load(.acquire)) {
            tracker.reset();
            sess.io.sleep(.fromMilliseconds(50), .awake) catch break;
            continue;
        }
        tickHandsFree(sess, &tracker);
        sess.io.sleep(.fromMilliseconds(25), .awake) catch break;
    }
}

fn handleRecordingEou(
    sess: *VoiceSession,
    vad: vad_mod.VadSnapshot,
    tracker: *HandsFreeTracker,
) void {
    if (vad.silence_ms < 200) {
        var cleared = false;
        sess.mu.lockUncancelable(sess.io);
        if (sess.eou_holding) {
            sess.eou_holding = false;
            cleared = true;
        }
        sess.mu.unlock(sess.io);
        if (cleared) sess.emitEvent(.{ .jev_status = .{ .text = "", .eou_holding = false } });
    }

    var should_commit = false;
    var eou_decision_ms: u64 = vad.silence_ms;

    if (vad.speech_ms >= 26_000 or vad.silence_ms >= 1800) {
        should_commit = true;
        sess.mu.lockUncancelable(sess.io);
        sess.eou_holding = false;
        sess.mu.unlock(sess.io);
        sess.emitEvent(.{ .jev_status = .{ .text = "EOU timeout -> send", .eou_holding = false } });
    } else if (vad.silence_ms >= 360 and vad.speech_ms >= 220) {
        const first_check = (tracker.eou_checked_voice == null or vad.last_voice_sample != tracker.eou_checked_voice.?);
        const second_check = (!tracker.eou_rechecked and vad.silence_ms >= 1200);
        if (first_check or second_check) {
            if (sess.extractTailDecisionWav(8000) catch null) |wav| {
                defer sess.gpa.free(wav);
                const t0 = dsp.nowNs(sess.io);
                if (sess.backend.decideFn(sess.backend.ctx, sess.gpa, "eou", wav)) |dec| {
                    const thresh: f32 = if (second_check) 0.40 else 0.50;
                    var jbuf: [64]u8 = undefined;
                    if (dec.probability >= thresh) {
                        should_commit = true;
                        eou_decision_ms = vad.silence_ms + dsp.elapsedMs(sess.io, t0);
                        const jmsg = std.mem.print(&jbuf, "EOU ✓ p={d:.2} ({d:.0}ms)", .{ dec.probability, dec.elapsed_ms }) catch "EOU ✓";
                        sess.mu.lockUncancelable(sess.io);
                        sess.eou_holding = false;
                        sess.mu.unlock(sess.io);
                        sess.emitEvent(.{ .jev_status = .{ .text = jmsg, .eou_holding = false } });
                    } else {
                        const jmsg = std.mem.print(&jbuf, "EOU hold p={d:.2} ({d:.0}ms)", .{ dec.probability, dec.elapsed_ms }) catch "EOU hold";
                        var holding = false;
                        sess.mu.lockUncancelable(sess.io);
                        if (sess.state == .listening and sess.hf_recording) {
                            sess.eou_holding = true;
                            holding = true;
                        }
                        sess.mu.unlock(sess.io);
                        if (holding) sess.emitEvent(.{ .jev_status = .{ .text = jmsg, .eou_holding = true } });
                    }
                    tracker.eou_checked_voice = vad.last_voice_sample;
                    if (second_check) tracker.eou_rechecked = true;
                } else |_| {
                    if (vad.silence_ms >= 850) {
                        should_commit = true;
                        sess.mu.lockUncancelable(sess.io);
                        sess.eou_holding = false;
                        sess.mu.unlock(sess.io);
                        sess.emitEvent(.{ .jev_status = .{ .text = "EOU offline (silence)", .eou_holding = false } });
                    }
                }
            }
        }
    }

    if (should_commit) {
        var clip_opt = sess.takeUtteranceClip() catch null;
        sess.mu.lockUncancelable(sess.io);
        sess.hf_recording = false;
        sess.eou_holding = false;
        sess.mu.unlock(sess.io);
        tracker.eou_checked_voice = null;
        tracker.eou_rechecked = false;

        if (clip_opt) |*clip| {
            if (clip.has_speech and clip.duration_ms >= 150) {
                sess.launchTurnWorker(clip.*, null, null, null, eou_decision_ms);
            } else {
                clip.deinit(sess.gpa);
                sess.transitionStateIf(.listening, .idle);
            }
        } else {
            sess.transitionStateIf(.listening, .idle);
        }
    }
}

fn handleSmartBargeIn(
    sess: *VoiceSession,
    vad: vad_mod.VadSnapshot,
    tracker: *HandsFreeTracker,
) void {
    if (!vad.in_speech or vad.speech_ms < 260) return;

    if (tracker.barge_utt_start == null or tracker.barge_utt_start.? != vad.utt_start_sample) {
        tracker.barge_utt_start = vad.utt_start_sample;
        tracker.barge_last_sustained_ms = 0;
        tracker.barge_brief_checked_voice = null;
    }

    const brief_done = vad.silence_ms >= 160;
    const sustained = vad.speech_ms >= 700;
    if (!brief_done and !sustained) return;

    // Rule 2 (`#81`): speech reaching 1200 ms stops tau unconditionally, keeping the
    // full utterance from its first word (`utt_start_sample` untouched).
    if (vad.speech_ms >= 1200) {
        commitBargeIn(sess, tracker, "barge-in ✂ >=1.2s");
        return;
    }

    if (brief_done) {
        // Rule 1 & Rule 4 (`#81`): short utterance has ended — decide using both words (STT)
        // and Jev `barge_in` probability, with stop/backchannel cue lists taking priority.
        if (tracker.barge_brief_checked_voice) |prev_v| {
            if (prev_v == vad.last_voice_sample) return;
        }
        tracker.barge_brief_checked_voice = vad.last_voice_sample;

        var dec_opt: ?backend_mod.DecideResult = null;
        var verdict: barge_words.WordVerdict = .neutral;
        if (sess.extractTailDecisionWav(4000) catch null) |wav| {
            defer sess.gpa.free(wav);
            if (sess.backend.decideFn(sess.backend.ctx, sess.gpa, "barge_in", wav)) |dec| {
                dec_opt = dec;
            } else |err| {
                log.debug("barge_in decide unavailable: {t}", .{err});
            }
            var vbuf: [32]u8 = undefined;
            var lbuf: [16]u8 = undefined;
            const vl = sess.copyVoiceLang(&vbuf, &lbuf);
            if (sess.backend.transcribeFn(sess.backend.ctx, sess.gpa, wav, vl.lang)) |stt_val| {
                var stt = stt_val;
                defer stt.deinit(sess.gpa);
                verdict = barge_words.classify(vl.lang, stt.text);
            } else |err| {
                log.debug("barge_in short stt unavailable: {t}", .{err});
            }
        }

        const is_backchannel = switch (verdict) {
            .stop => false,
            .backchannel => true,
            .neutral => if (dec_opt) |d| d.probability >= 0.60 else false,
        };

        var jbuf: [64]u8 = undefined;
        if (is_backchannel) {
            sess.resetVadUtterance();
            tracker.barge_utt_start = null;
            tracker.barge_last_sustained_ms = 0;
            tracker.barge_brief_checked_voice = null;
            const jmsg = if (dec_opt) |d|
                std.mem.print(&jbuf, "backchannel ✓ p={d:.2} ({d:.0}ms)", .{ d.probability, d.elapsed_ms }) catch "backchannel ✓"
            else
                "backchannel ✓";
            sess.emitEvent(.{ .jev_status = .{ .text = jmsg, .eou_holding = false } });
        } else {
            const jmsg = if (dec_opt) |d|
                std.mem.print(&jbuf, "barge-in ✂ p={d:.2} ({d:.0}ms)", .{ d.probability, d.elapsed_ms }) catch "barge-in ✂"
            else
                "barge-in ✂";
            commitBargeIn(sess, tracker, jmsg);
        }
        return;
    }

    // Rule 1 & Rule 3 (`#81`): speech is STILL ongoing (`700 <= speech_ms < 1200`, `!brief_done`).
    // Check at 700 ms (and re-check at +250 ms intervals): low probability cuts immediately,
    // high probability WAITS without ever dropping or resetting the utterance.
    if (tracker.barge_last_sustained_ms != 0 and vad.speech_ms < tracker.barge_last_sustained_ms + 250) {
        return;
    }
    tracker.barge_last_sustained_ms = vad.speech_ms;

    var dec_opt: ?backend_mod.DecideResult = null;
    if (sess.extractTailDecisionWav(4000) catch null) |wav| {
        defer sess.gpa.free(wav);
        if (sess.backend.decideFn(sess.backend.ctx, sess.gpa, "barge_in", wav)) |dec| {
            dec_opt = dec;
        } else |err| {
            log.debug("barge_in sustained decide unavailable: {t}", .{err});
        }
    }

    var jbuf: [64]u8 = undefined;
    if (dec_opt) |d| {
        if (d.probability >= 0.60) {
            const jmsg = std.mem.print(&jbuf, "barge-in wait p={d:.2} ({d:.0}ms)", .{ d.probability, d.elapsed_ms }) catch "barge-in wait";
            sess.emitEvent(.{ .jev_status = .{ .text = jmsg, .eou_holding = false } });
            return;
        }
        const jmsg = std.mem.print(&jbuf, "barge-in ✂ p={d:.2} ({d:.0}ms)", .{ d.probability, d.elapsed_ms }) catch "barge-in ✂";
        commitBargeIn(sess, tracker, jmsg);
    } else {
        commitBargeIn(sess, tracker, "barge-in ✂");
    }
}

fn commitBargeIn(sess: *VoiceSession, tracker: *HandsFreeTracker, jmsg: []const u8) void {
    sess.interruptActive();
    var transitioned = false;
    sess.mu.lockUncancelable(sess.io);
    if (sess.state != .listening) {
        sess.state = .listening;
        transitioned = true;
    }
    sess.hf_recording = true;
    sess.eou_holding = false;
    sess.mu.unlock(sess.io);
    sess.emitEvent(.{ .jev_status = .{ .text = jmsg, .eou_holding = false } });
    if (transitioned) sess.emitEvent(.{ .state = .listening });
    tracker.eou_checked_voice = null;
    tracker.eou_rechecked = false;
    tracker.barge_utt_start = null;
    tracker.barge_last_sustained_ms = 0;
    tracker.barge_brief_checked_voice = null;
}
