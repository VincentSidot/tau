//! Voice turn orchestration worker (`turnWorkerMain`), live word-in/frame-out
//! TTS streaming session (`LiveTtsSession`), and `TurnStreamBridge` (`#76`).

const std = @import("std");
const protocol = @import("protocol");
const dsp = @import("dsp.zig");
const splitter = @import("splitter.zig");
const backend_mod = @import("backend.zig");
const session_mod = @import("session.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;
const VoiceSession = session_mod.VoiceSession;

/// Heap-allocated context transferred to `turnWorkerMain`.
pub const TurnJobCtx = struct {
    sess: *VoiceSession,
    clip: dsp.RecordedClip,
    preset_text: ?[]u8 = null,
    source: ?[]u8 = null,
    task_id: ?[]u8 = null,
    epoch: u64,
    eou_ms: u64,

    /// Frees owned clip, optional preset/source/task buffers, and `self`.
    pub fn deinit(self: *TurnJobCtx) void {
        const gpa = self.sess.gpa;
        self.clip.deinit(gpa);
        if (self.preset_text) |pt| gpa.free(pt);
        if (self.source) |s| gpa.free(s);
        if (self.task_id) |t| gpa.free(t);
        gpa.destroy(self);
    }
};

const ImagePrepJob = struct {
    backend: backend_mod.Backend,
    gpa: Allocator,
    uri: ?[]u8 = null,

    fn run(self: *@This()) void {
        if (self.backend.prepareImagesFn) |f| {
            self.uri = f(self.backend.ctx, self.gpa);
        }
    }
};

const LiveTtsSession = struct {
    sess: *VoiceSession,
    epoch: u64,
    turn_start_ns: i96,
    tts_req_ns: i96,
    active_style: ?splitter.VoiceStyle = null,
    stream: backend_mod.TtsStream,
    reader_thread: ?std.Thread = null,
    finish_sent: bool = false,

    fn start(
        sess: *VoiceSession,
        ep: u64,
        turn_start_ns: i96,
        style: ?splitter.VoiceStyle,
    ) ?*@This() {
        const open_fn = sess.backend.openTtsStreamFn orelse return null;
        var vbuf: [32]u8 = undefined;
        var lbuf: [16]u8 = undefined;
        const vl = sess.copyVoiceLang(&vbuf, &lbuf);

        const req_ns = dsp.nowNs(sess.io);
        const stream = open_fn(sess.backend.ctx, sess.gpa, vl.voice, vl.lang, vl.speed, style) orelse return null;
        const lt = sess.gpa.create(@This()) catch {
            stream.close();
            return null;
        };
        lt.* = .{
            .sess = sess,
            .epoch = ep,
            .turn_start_ns = turn_start_ns,
            .tts_req_ns = req_ns,
            .active_style = style,
            .stream = stream,
        };
        sess.setActiveTtsStream(stream);
        lt.reader_thread = std.Thread.spawn(.{}, readerMain, .{lt}) catch {
            sess.setActiveTtsStream(null);
            stream.close();
            sess.gpa.destroy(lt);
            return null;
        };
        return lt;
    }

    fn readerMain(self: *@This()) void {
        const sess = self.sess;
        sess.setStateIfEpoch(self.epoch, .speaking);

        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(sess.gpa);
        var got_first_audio = false;
        var prev_src_end: usize = 0;

        while (sess.epoch.load(.acquire) == self.epoch and !sess.speech_cancel.load(.acquire) and !sess.transport_detached.load(.acquire)) {
            const frame = self.stream.readFrame(sess.gpa, &scratch) orelse break;
            if (frame.tag == 0x11 or frame.tag == 0x12) break;
            if (frame.tag != 0x10 or frame.payload.len == 0) continue;

            const start_ms = sess.writtenSpeechMs();
            const spoken_end: usize = @intCast(frame.spoken_src_end);
            if (spoken_end > prev_src_end) {
                sess.emitEvent(.{ .say = .{
                    .from = prev_src_end,
                    .to = spoken_end,
                    .at_ms = start_ms,
                } });
            }

            _ = sess.speech_written_bytes.fetchAdd(@intCast(frame.payload.len), .acq_rel);
            const end_ms = sess.writtenSpeechMs();

            sess.mu.lockUncancelable(sess.io);
            sess.active_metrics.pcm_bytes += frame.payload.len;
            if (!got_first_audio) {
                got_first_audio = true;
                if (sess.active_metrics.ttfa_ms == null) {
                    sess.active_metrics.ttfa_ms = dsp.elapsedMs(sess.io, self.turn_start_ns);
                }
                if (sess.active_metrics.tts_http_first_byte_ms == null) {
                    sess.active_metrics.tts_http_first_byte_ms = dsp.elapsedMs(sess.io, self.tts_req_ns);
                }
                if (sess.active_metrics.tts_queue_wait_ms == null) {
                    sess.active_metrics.tts_queue_wait_ms = 0;
                }
            }
            if (spoken_end >= prev_src_end and end_ms > start_ms) {
                sess.heard_mapper.record(sess.gpa, .{
                    .src_start = prev_src_end,
                    .src_end = spoken_end,
                    .audio_start_ms = start_ms,
                    .audio_end_ms = end_ms,
                }) catch |err| {
                    log.warn("stream heard_mapper record failed: {t}", .{err});
                };
                prev_src_end = spoken_end;
            }
            sess.mu.unlock(sess.io);

            if (!sess.sink.onPcmFn(sess.sink.ctx, frame.payload)) break;
        }
    }

    fn sendFinish(self: *@This()) void {
        if (!self.finish_sent) {
            self.finish_sent = true;
            _ = self.stream.sendFinish();
        }
    }

    fn joinAndDestroy(self: *@This()) void {
        self.sendFinish();
        if (self.reader_thread) |t| t.join();
        self.sess.setActiveTtsStream(null);
        self.stream.close();
        self.sess.gpa.destroy(self);
    }
};

const TurnStreamBridge = struct {
    sess: *VoiceSession,
    epoch: u64,
    turn_start_ns: i96,
    got_first_tok: bool = false,
    tag_filter: splitter.StyleTagFilter = .{},
    filtered_buf: std.ArrayList(u8) = .empty,
    wf: splitter.WordFeeder = .{},
    chunks: std.ArrayList(splitter.SpeechChunk) = .empty,
    live_tts: ?*LiveTtsSession = null,
    stream_unsupported: bool = false,

    fn deinit(self: *@This()) void {
        if (self.live_tts) |lt| lt.joinAndDestroy();
        for (self.chunks.items) |*c| c.deinit(self.sess.gpa);
        self.chunks.deinit(self.sess.gpa);
        self.filtered_buf.deinit(self.sess.gpa);
        self.wf.deinit(self.sess.gpa);
    }

    fn onRunId(raw_ctx: *anyopaque, run_id: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        if (self.sess.epoch.load(.acquire) != self.epoch) return;
        self.sess.emitEvent(.{ .turn_started = .{ .run_id = run_id } });
    }

    fn onEvent(raw_ctx: *anyopaque, ev: protocol.TurnEvent) void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        if (self.sess.epoch.load(.acquire) != self.epoch or self.sess.transport_detached.load(.acquire)) return;

        switch (ev.type) {
            .reasoning => {
                if (ev.text) |t| {
                    self.recordFirstTok();
                    self.sess.emitEvent(.{ .assistant_reasoning = .{ .text = t } });
                }
            },
            .delta => {
                if (ev.text) |t| {
                    self.filtered_buf.clearRetainingCapacity();
                    self.tag_filter.pushList(self.sess.gpa, t, &self.filtered_buf) catch return;
                    self.wf.setStyle(self.tag_filter.active_style);
                    const clean = self.filtered_buf.items;

                    self.recordFirstTok();
                    if (clean.len > 0) {
                        self.sess.mu.lockUncancelable(self.sess.io);
                        self.sess.active_assistant_text.appendSlice(self.sess.gpa, clean) catch |err| {
                            log.warn("voice assistant text append failed: {t}", .{err});
                        };
                        self.sess.mu.unlock(self.sess.io);
                        self.sess.emitEvent(.{ .assistant_delta = .{ .text = clean } });

                        self.chunks.clearRetainingCapacity();
                        self.wf.pushDelta(self.sess.gpa, clean, &self.chunks) catch return;
                        for (self.chunks.items) |ch| self.dispatchWordChunk(ch);
                        self.chunks.clearRetainingCapacity();
                    }
                }
            },
            .tool_start, .tool_call_request => self.handleToolStart(ev.name),
            .@"error" => {
                self.sess.emitEvent(.{ .@"error" = .{
                    .code = "turn_error",
                    .message = ev.message orelse "turn error",
                } });
            },
            .usage, .turn_done => {
                if (ev.prompt_tokens != null or ev.cached_tokens != null) {
                    self.sess.emitEvent(.{ .assistant_usage = .{
                        .prompt_tokens = ev.prompt_tokens orelse 0,
                        .cached_tokens = ev.cached_tokens orelse 0,
                    } });
                }
            },
            .progress, .steer_applied, .approval_required, .approval_resolved, .resync, .image_plan, .image_version, .image_audit, .image_kept, .image_stage, .image_step, .image_done, .tool_end, .task_progress, .task_done => {},
        }
    }

    fn recordFirstTok(self: *@This()) void {
        if (!self.got_first_tok) {
            self.got_first_tok = true;
            const ttft = dsp.elapsedMs(self.sess.io, self.turn_start_ns);
            self.sess.mu.lockUncancelable(self.sess.io);
            if (self.sess.active_metrics.ttft_ms == null) self.sess.active_metrics.ttft_ms = ttft;
            self.sess.mu.unlock(self.sess.io);
        }
    }

    fn flushTagPending(self: *@This()) void {
        self.filtered_buf.clearRetainingCapacity();
        self.tag_filter.flushList(self.sess.gpa, &self.filtered_buf) catch return;
        if (self.filtered_buf.items.len == 0) return;
        self.sess.mu.lockUncancelable(self.sess.io);
        self.sess.active_assistant_text.appendSlice(self.sess.gpa, self.filtered_buf.items) catch |err| {
            log.warn("voice tag flush append failed: {t}", .{err});
        };
        self.sess.mu.unlock(self.sess.io);
        self.sess.emitEvent(.{ .assistant_delta = .{ .text = self.filtered_buf.items } });
        self.wf.setStyle(self.tag_filter.active_style);
        self.chunks.clearRetainingCapacity();
        self.wf.pushDelta(self.sess.gpa, self.filtered_buf.items, &self.chunks) catch return;
        for (self.chunks.items) |ch| self.dispatchWordChunk(ch);
        self.chunks.clearRetainingCapacity();
    }

    fn dispatchWordChunk(self: *@This(), ch: splitter.SpeechChunk) void {
        if (self.sess.speech_cancel.load(.acquire) or self.sess.transport_detached.load(.acquire)) {
            var owned = ch;
            owned.deinit(self.sess.gpa);
            return;
        }
        self.sess.mu.lockUncancelable(self.sess.io);
        if (self.sess.active_metrics.first_chunk_ms == null) {
            self.sess.active_metrics.first_chunk_ms = dsp.elapsedMs(self.sess.io, self.turn_start_ns);
            self.sess.active_metrics.chunk0_bytes = ch.text.len;
        }
        self.sess.mu.unlock(self.sess.io);

        if (self.live_tts) |lt| {
            if (lt.finish_sent or lt.active_style != ch.style) {
                lt.joinAndDestroy();
                self.live_tts = null;
            }
        }
        if (self.live_tts == null and !self.stream_unsupported) {
            if (LiveTtsSession.start(self.sess, self.epoch, self.turn_start_ns, ch.style)) |lt| {
                self.live_tts = lt;
            } else {
                self.stream_unsupported = true;
            }
        }
        if (self.live_tts) |lt| {
            const ok = lt.stream.sendText(ch.text, @intCast(ch.src_end));
            var owned = ch;
            owned.deinit(self.sess.gpa);
            if (!ok) {
                lt.joinAndDestroy();
                self.live_tts = null;
            }
            return;
        }
        self.sess.enqueueTts(self.epoch, ch, self.turn_start_ns, true);
    }

    fn handleToolStart(self: *@This(), name_opt: ?[]const u8) void {
        self.flushTagPending();
        self.chunks.clearRetainingCapacity();
        self.wf.finish(self.sess.gpa, &self.chunks) catch |err| {
            log.warn("voice pre-tool word feeder finish failed: {t}", .{err});
        };
        for (self.chunks.items) |ch| self.dispatchWordChunk(ch);
        self.chunks.clearRetainingCapacity();
        if (self.live_tts) |lt| lt.sendFinish();

        var added_sep = false;
        self.sess.mu.lockUncancelable(self.sess.io);
        if (self.sess.active_assistant_text.items.len > 0) {
            const last = self.sess.active_assistant_text.items[self.sess.active_assistant_text.items.len - 1];
            if (last != '\n' and last != ' ') {
                if (self.sess.active_assistant_text.append(self.sess.gpa, '\n')) |_| {
                    added_sep = true;
                } else |err| {
                    log.warn("voice pre-tool sep append failed: {t}", .{err});
                }
            }
        }
        self.sess.mu.unlock(self.sess.io);
        if (added_sep) {
            self.wf.raw.append(self.sess.gpa, '\n') catch |err| {
                log.warn("voice feeder sep align failed: {t}", .{err});
            };
            self.wf.cursor = self.wf.raw.items.len;
        }
        if (name_opt) |n| {
            self.sess.emitEvent(.{ .assistant_tool = .{ .name = n } });
        }
    }
};

/// Executes one voice turn end-to-end: parallel optional image prep + STT/mood,
/// `heard` emission, LLM turn streaming, live/chunked TTS dispatch, and cleanup.
pub fn turnWorkerMain(ctx: *TurnJobCtx) void {
    const sess = ctx.sess;
    const ep = ctx.epoch;
    defer ctx.deinit();

    const is_wakeup = ctx.source != null and std.mem.eql(u8, ctx.source.?, "task");
    var img_job: ImagePrepJob = .{ .backend = sess.backend, .gpa = sess.gpa };
    var img_thread: ?std.Thread = if (!is_wakeup and sess.backend.prepareImagesFn != null)
        std.Thread.spawn(.{}, ImagePrepJob.run, .{&img_job}) catch null
    else
        null;
    defer {
        if (img_thread) |t| t.join();
        if (img_job.uri) |u| sess.gpa.free(u);
    }

    var stt_res_opt: ?backend_mod.SttResult = null;
    defer if (stt_res_opt) |*r| r.deinit(sess.gpa);
    var stt_ms: ?u64 = null;

    const transcript: []const u8 = blk: {
        if (ctx.preset_text) |pt| {
            break :blk std.mem.trim(u8, pt, " \t\r\n");
        }
        var vbuf: [32]u8 = undefined;
        var lbuf: [16]u8 = undefined;
        const vl = sess.copyVoiceLang(&vbuf, &lbuf);
        const stt_t0 = dsp.nowNs(sess.io);
        stt_res_opt = sess.backend.transcribeFn(sess.backend.ctx, sess.gpa, ctx.clip.wav, vl.lang) catch |err| {
            if (sess.epoch.load(.acquire) == ep) {
                sess.setStateIfEpoch(ep, .idle);
                sess.emitEvent(.{ .@"error" = .{
                    .code = "stt_error",
                    .message = switch (err) {
                        error.InsufficientMemory => "insufficient memory for STT",
                        else => "STT request failed",
                    },
                } });
            }
            return;
        };
        stt_ms = dsp.elapsedMs(sess.io, stt_t0);
        if (sess.epoch.load(.acquire) != ep or sess.quit_flag.load(.acquire)) return;
        break :blk std.mem.trim(u8, stt_res_opt.?.text, " \t\r\n");
    };

    if (transcript.len == 0) {
        sess.setStateIfEpoch(ep, .idle);
        return;
    }

    if (img_thread) |t| {
        t.join();
        img_thread = null;
    }

    const mood_opt: ?backend_mod.MoodInfo = if (!is_wakeup and stt_res_opt != null) stt_res_opt.?.mood else null;
    const mood_active = isMoodCueActive(mood_opt, transcript, ctx.clip.duration_ms);

    sess.mu.lockUncancelable(sess.io);
    if (sess.epoch.load(.acquire) != ep) {
        sess.mu.unlock(sess.io);
        return;
    }
    sess.active_metrics.stt_ms = stt_ms;
    var eff_buf: [16]u8 = undefined;
    const eff_len = sess.thinking_len;
    @memcpy(eff_buf[0..eff_len], sess.thinking_buf[0..eff_len]);
    var app_buf: [16]u8 = undefined;
    const app_len = sess.approvals_len;
    @memcpy(app_buf[0..app_len], sess.approvals_buf[0..app_len]);
    const state_changed = sess.state != .thinking;
    sess.state = .thinking;
    sess.mu.unlock(sess.io);

    sess.emitEvent(.{ .heard = .{
        .text = transcript,
        .final = true,
        .voice_ms = ctx.clip.duration_ms,
        .stt_ms = stt_ms,
        .has_screen = img_job.uri != null,
        .mood_label = if (mood_opt) |m| m.label else "",
        .mood_coarse = if (mood_opt) |m| m.coarse else "",
        .mood_confidence = if (mood_opt) |m| m.confidence else 0.0,
        .mood_active = mood_active,
        .is_wakeup = is_wakeup,
        .source = ctx.source,
        .task_id = ctx.task_id,
    } });
    if (state_changed) sess.emitEvent(.{ .state = .thinking });

    var mood_prefixed: ?[]u8 = null;
    defer if (mood_prefixed) |mp| sess.gpa.free(mp);
    const user_for_llm: []const u8 = if (mood_active) blk: {
        mood_prefixed = sess.gpa.print("[ton vocal: {s}]\n{s}", .{ mood_opt.?.coarse, transcript }) catch break :blk transcript;
        break :blk mood_prefixed.?;
    } else transcript;

    var bundled: ?[]u8 = null;
    defer if (bundled) |b| sess.gpa.free(b);
    const effective_content: []const u8 = if (!is_wakeup and sess.backend.bundleUserTextFn != null) blk: {
        bundled = sess.backend.bundleUserTextFn.?(sess.backend.ctx, sess.gpa, user_for_llm);
        break :blk bundled orelse user_for_llm;
    } else user_for_llm;

    var img_arr: [1][]const u8 = undefined;
    var imgs: []const []const u8 = &.{};
    if (img_job.uri) |u| {
        img_arr[0] = u;
        imgs = &img_arr;
    }

    const turn_start_ns = dsp.nowNs(sess.io);
    var bridge: TurnStreamBridge = .{
        .sess = sess,
        .epoch = ep,
        .turn_start_ns = turn_start_ns,
    };
    defer bridge.deinit();

    sess.backend.runTurnFn(
        sess.backend.ctx,
        sess.gpa,
        .{
            .content = effective_content,
            .images = imgs,
            .reasoning_effort = eff_buf[0..eff_len],
            .approvals = app_buf[0..app_len],
            .source = ctx.source,
            .task_id = ctx.task_id,
            .detach_on_disconnect = sess.detach_on_disconnect,
        },
        &sess.turn_cancel,
        &sess.transport_detached,
        .{
            .ctx = &bridge,
            .onRunIdFn = TurnStreamBridge.onRunId,
            .onEventFn = TurnStreamBridge.onEvent,
        },
    ) catch |err| {
        if (sess.epoch.load(.acquire) == ep and !sess.turn_cancel.load(.acquire) and !sess.transport_detached.load(.acquire)) {
            sess.emitEvent(.{ .@"error" = .{
                .code = switch (err) {
                    error.Unavailable => "daemon_disconnected",
                    error.InsufficientMemory => "insufficient_memory",
                    else => "turn_error",
                },
                .message = switch (err) {
                    error.Unavailable => "tau daemon disconnected",
                    else => "LLM stream error",
                },
            } });
        }
    };

    if (sess.epoch.load(.acquire) == ep and !sess.speech_cancel.load(.acquire) and !sess.transport_detached.load(.acquire)) {
        bridge.flushTagPending();
        bridge.chunks.clearRetainingCapacity();
        bridge.wf.finish(sess.gpa, &bridge.chunks) catch |err| {
            log.warn("word feeder finish failed: {t}", .{err});
        };
        for (bridge.chunks.items) |ch| bridge.dispatchWordChunk(ch);
        bridge.chunks.clearRetainingCapacity();
    }
    if (bridge.live_tts) |lt| {
        lt.joinAndDestroy();
        bridge.live_tts = null;
    }

    sess.mu.lockUncancelable(sess.io);
    if (sess.epoch.load(.acquire) == ep) {
        sess.turn_stream_done = true;
    }
    sess.mu.unlock(sess.io);
    sess.tts_mu.lockUncancelable(sess.io);
    sess.tts_cond.signal(sess.io);
    sess.tts_mu.unlock(sess.io);
}

fn isMoodCueActive(mood_info: ?backend_mod.MoodInfo, transcript: []const u8, duration_ms: u64) bool {
    const m = mood_info orelse return false;
    var wc: usize = 0;
    var it = std.mem.tokenizeAny(u8, transcript, " \t\r\n");
    while (it.next() != null) wc += 1;
    const is_short_utt = duration_ms < 1000 or wc < 3;
    const min_conf: f32 = if (is_short_utt) 0.92 else 0.80;
    return m.confidence >= min_conf and m.coarse.len > 0 and !std.mem.eql(u8, m.coarse, "neutral");
}
