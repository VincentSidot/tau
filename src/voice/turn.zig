//! Voice turn orchestration worker (`turnWorkerMain` + `eventsWorkerMain`),
//! live word-in/frame-out VoXtream3 streaming bridge, and STT + mood dispatch
//! (extracted from `src/voice/root.zig`).

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const audio = @import("audio.zig");
const splitter = @import("splitter.zig");
const tui = @import("ui.zig");
const screen = @import("screen.zig");
const voice = @import("root.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;
const VoiceApp = voice.VoiceApp;

/// Heap-allocated context transferred to `turnWorkerMain`.
pub const TurnCtx = struct {
    app: *VoiceApp,
    clip: audio.RecordedClip,
    preset_text: ?[]u8 = null,
    source: ?[]u8 = null,
    task_id: ?[]u8 = null,
    epoch: u64,
};

const MoodJson = struct {
    label: []const u8 = "",
    coarse: []const u8 = "",
    confidence: f32 = 0.0,
};

const SttJson = struct {
    text: []const u8 = "",
    mood: ?MoodJson = null,
};

const ScreenCapJob = struct {
    gpa: Allocator,
    io: std.Io,
    uri: ?[]u8 = null,

    fn run(job: *@This()) void {
        job.uri = screen.captureDesktopDataUri(job.gpa, job.io) catch null;
    }
};

const LiveTtsSession = struct {
    app: *VoiceApp,
    epoch: u64,
    assistant_idx: usize,
    turn_start_ns: i96,
    tts_req_ns: i96,
    active_style: ?splitter.VoiceStyle = null,
    client: http.TtsStreamClient,
    reader_thread: ?std.Thread = null,
    finish_sent: bool = false,

    fn start(
        app_ptr: *VoiceApp,
        ep_id: u64,
        a_idx: usize,
        t_start_ns: i96,
        style: ?splitter.VoiceStyle,
    ) ?*@This() {
        app_ptr.mu.lockUncancelable(app_ptr.io);
        const v_name = app_ptr.currentVoiceLocked();
        var v_buf: [32]u8 = @splat(0);
        const v_len = @min(v_name.len, v_buf.len);
        @memcpy(v_buf[0..v_len], v_name[0..v_len]);
        const spd = app_ptr.speed;
        app_ptr.mu.unlock(app_ptr.io);

        const req_ns = voice.nowNs(app_ptr.io);
        const style_str: ?[]const u8 = if (style) |s| s.asStr() else null;
        const client = http.TtsStreamClient.open(app_ptr.io, app_ptr.endpoint, v_buf[0..v_len], app_ptr.lang, spd, style_str) catch return null;
        const sess = app_ptr.gpa.create(@This()) catch {
            var c = client;
            c.close();
            return null;
        };
        sess.* = .{
            .app = app_ptr,
            .epoch = ep_id,
            .assistant_idx = a_idx,
            .turn_start_ns = t_start_ns,
            .tts_req_ns = req_ns,
            .active_style = style,
            .client = client,
        };
        app_ptr.setActiveTtsStream(&sess.client);
        sess.reader_thread = std.Thread.spawn(.{}, readerMain, .{sess}) catch {
            app_ptr.setActiveTtsStream(null);
            sess.client.close();
            app_ptr.gpa.destroy(sess);
            return null;
        };
        return sess;
    }

    fn readerMain(self: *@This()) void {
        const app_ptr = self.app;
        if (!app_ptr.ensurePlayerForEpoch(self.epoch, self.assistant_idx)) {
            self.client.abort();
            return;
        }
        app_ptr.mu.lockUncancelable(app_ptr.io);
        if (app_ptr.epoch.load(.acquire) == self.epoch) app_ptr.state = .speaking;
        app_ptr.mu.unlock(app_ptr.io);

        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(app_ptr.gpa);
        var got_first_audio = false;
        var prev_src_end: usize = 0;

        while (app_ptr.epoch.load(.acquire) == self.epoch and !app_ptr.turn_cancel.load(.acquire)) {
            const frame = self.client.readFrame(app_ptr.gpa, &scratch) orelse break;
            if (frame.tag == 0x11 or frame.tag == 0x12) break;
            if (frame.tag != 0x10 or frame.payload.len == 0) continue;

            app_ptr.mu.lockUncancelable(app_ptr.io);
            if (self.assistant_idx < app_ptr.items.items.len) {
                const it = &app_ptr.items.items[self.assistant_idx];
                it.pcm_bytes += frame.payload.len;
                if (!got_first_audio) {
                    got_first_audio = true;
                    const ttfa = voice.elapsedMs(app_ptr.io, self.turn_start_ns);
                    const http_fb = voice.elapsedMs(app_ptr.io, self.tts_req_ns);
                    if (it.ttfa_ms == null) it.ttfa_ms = ttfa;
                    if (it.tts_http_first_byte_ms == null) it.tts_http_first_byte_ms = http_fb;
                    if (it.tts_queue_wait_ms == null) it.tts_queue_wait_ms = 0;
                }
            }
            app_ptr.mu.unlock(app_ptr.io);

            var start_ms: u64 = 0;
            var end_ms: u64 = 0;
            if (!app_ptr.no_play) {
                app_ptr.player_mu.lockUncancelable(app_ptr.io);
                if (app_ptr.active_player) |*p| {
                    start_ms = p.writtenMs();
                    p.writeBytes(frame.payload) catch {
                        app_ptr.player_mu.unlock(app_ptr.io);
                        break;
                    };
                    end_ms = p.writtenMs();
                }
                app_ptr.player_mu.unlock(app_ptr.io);
            } else {
                const dur_ms: u64 = (frame.payload.len / 2) * 1000 / audio.playback_sample_rate;
                end_ms = start_ms + dur_ms;
            }

            const spoken_end: usize = @intCast(frame.spoken_src_end);
            if (spoken_end >= prev_src_end and end_ms > start_ms) {
                app_ptr.mu.lockUncancelable(app_ptr.io);
                app_ptr.heard_mapper.record(app_ptr.gpa, .{
                    .src_start = prev_src_end,
                    .src_end = spoken_end,
                    .audio_start_ms = start_ms,
                    .audio_end_ms = end_ms,
                }) catch |err| {
                    log.warn("stream heard_mapper record failed: {t}", .{err});
                };
                app_ptr.mu.unlock(app_ptr.io);
                prev_src_end = spoken_end;
            }
        }
    }

    fn sendFinish(self: *@This()) void {
        if (!self.finish_sent) {
            self.finish_sent = true;
            _ = self.client.sendFinish();
        }
    }

    fn joinAndDestroy(self: *@This()) void {
        self.sendFinish();
        if (self.reader_thread) |t| t.join();
        self.app.setActiveTtsStream(null);
        self.client.close();
        self.app.gpa.destroy(self);
    }
};

const TurnStreamState = struct {
    app: *VoiceApp,
    epoch: u64,
    assistant_idx: usize,
    turn_start_ns: i96,
    got_first_tok: bool = false,
    tag_filter: splitter.StyleTagFilter = .{},
    filtered_buf: std.ArrayList(u8) = .empty,
    wf: splitter.WordFeeder = .{},
    chunks: std.ArrayList(splitter.SpeechChunk) = .empty,
    live_tts: ?*LiveTtsSession = null,
    stream_unsupported: bool = false,

    fn flushTagPending(self: *@This()) void {
        self.filtered_buf.clearRetainingCapacity();
        self.tag_filter.flushList(self.app.gpa, &self.filtered_buf) catch return;
        if (self.filtered_buf.items.len == 0) return;
        self.app.mu.lockUncancelable(self.app.io);
        if (self.assistant_idx < self.app.items.items.len) {
            self.app.items.items[self.assistant_idx].text.appendSlice(self.app.gpa, self.filtered_buf.items) catch |err| {
                log.warn("voice tag flush append failed: {t}", .{err});
            };
        }
        self.app.mu.unlock(self.app.io);
        self.wf.setStyle(self.tag_filter.active_style);
        self.chunks.clearRetainingCapacity();
        self.wf.pushDelta(self.app.gpa, self.filtered_buf.items, &self.chunks) catch return;
        for (self.chunks.items) |ch| {
            self.dispatchWordChunk(ch);
        }
        self.chunks.clearRetainingCapacity();
    }

    fn dispatchWordChunk(self: *@This(), ch: splitter.SpeechChunk) void {
        self.app.mu.lockUncancelable(self.app.io);
        if (self.assistant_idx < self.app.items.items.len) {
            const it = &self.app.items.items[self.assistant_idx];
            if (it.first_chunk_ms == null) {
                it.first_chunk_ms = voice.elapsedMs(self.app.io, self.turn_start_ns);
                it.chunk0_bytes = ch.text.len;
            }
        }
        self.app.mu.unlock(self.app.io);

        if (self.live_tts) |lt| {
            if (lt.finish_sent or lt.active_style != ch.style) {
                lt.joinAndDestroy();
                self.live_tts = null;
            }
        }
        if (self.live_tts == null and !self.stream_unsupported) {
            if (LiveTtsSession.start(self.app, self.epoch, self.assistant_idx, self.turn_start_ns, ch.style)) |sess| {
                self.live_tts = sess;
            } else {
                self.stream_unsupported = true;
            }
        }
        if (self.live_tts) |lt| {
            const ok = lt.client.sendText(ch.text, @intCast(ch.src_end));
            var owned = ch;
            owned.deinit(self.app.gpa);
            if (!ok) {
                lt.joinAndDestroy();
                self.live_tts = null;
            }
            return;
        }
        self.app.enqueueTts(self.epoch, self.assistant_idx, ch, self.turn_start_ns, true);
    }

    fn onJsonLine(raw_ctx: *anyopaque, json_payload: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        if (self.app.epoch.load(.acquire) != self.epoch) return;

        const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.app.gpa, json_payload, .{
            .ignore_unknown_fields = true,
        }) catch return;
        defer parsed.deinit();
        const ev = parsed.value;

        switch (ev.type) {
            .reasoning => {
                if (ev.text) |t| {
                    self.app.mu.lockUncancelable(self.app.io);
                    if (self.assistant_idx < self.app.items.items.len) {
                        const it = &self.app.items.items[self.assistant_idx];
                        if (!self.got_first_tok) {
                            self.got_first_tok = true;
                            it.ttft_ms = voice.elapsedMs(self.app.io, self.turn_start_ns);
                        }
                        it.thoughts.appendSlice(self.app.gpa, t) catch |err| {
                            log.warn("voice thoughts append failed: {t}", .{err});
                        };
                    }
                    self.app.mu.unlock(self.app.io);
                }
            },
            .delta => {
                if (ev.text) |t| {
                    self.filtered_buf.clearRetainingCapacity();
                    self.tag_filter.pushList(self.app.gpa, t, &self.filtered_buf) catch return;
                    self.wf.setStyle(self.tag_filter.active_style);
                    const clean_delta = self.filtered_buf.items;

                    self.app.mu.lockUncancelable(self.app.io);
                    if (self.assistant_idx < self.app.items.items.len) {
                        const it = &self.app.items.items[self.assistant_idx];
                        if (!self.got_first_tok) {
                            self.got_first_tok = true;
                            it.ttft_ms = voice.elapsedMs(self.app.io, self.turn_start_ns);
                        }
                        if (clean_delta.len > 0) {
                            it.text.appendSlice(self.app.gpa, clean_delta) catch |err| {
                                log.warn("voice delta append failed: {t}", .{err});
                            };
                        }
                    }
                    self.app.mu.unlock(self.app.io);

                    if (clean_delta.len > 0) {
                        self.chunks.clearRetainingCapacity();
                        self.wf.pushDelta(self.app.gpa, clean_delta, &self.chunks) catch return;
                        for (self.chunks.items) |ch| {
                            self.dispatchWordChunk(ch);
                        }
                        self.chunks.clearRetainingCapacity();
                    }
                }
            },
            .tool_start, .tool_call_request => self.handleToolStart(ev.name),
            .@"error" => {
                self.app.mu.lockUncancelable(self.app.io);
                self.app.setNoticeLocked(ev.message orelse "turn error");
                self.app.mu.unlock(self.app.io);
            },
            .usage, .turn_done => {
                self.app.mu.lockUncancelable(self.app.io);
                if (self.assistant_idx < self.app.items.items.len) {
                    const it = &self.app.items.items[self.assistant_idx];
                    if (ev.prompt_tokens) |pt| it.prompt_tokens = pt;
                    if (ev.cached_tokens) |ct| it.cached_tokens = ct;
                }
                self.app.mu.unlock(self.app.io);
            },
            .tool_end, .task_progress, .task_done => {},
        }
    }

    fn handleToolStart(self: *@This(), name_opt: ?[]const u8) void {
        self.flushTagPending();
        self.chunks.clearRetainingCapacity();
        self.wf.finish(self.app.gpa, &self.chunks) catch |err| {
            log.warn("voice pre-tool word feeder finish failed: {t}", .{err});
        };
        for (self.chunks.items) |ch| {
            self.dispatchWordChunk(ch);
        }
        self.chunks.clearRetainingCapacity();
        if (self.live_tts) |lt| lt.sendFinish();

        var added_sep = false;
        self.app.mu.lockUncancelable(self.app.io);
        if (name_opt) |n| {
            if (std.mem.eql(u8, n, "delegate_async")) self.app.active_tasks += 1;
        }
        if (self.assistant_idx < self.app.items.items.len) {
            const it = &self.app.items.items[self.assistant_idx];
            if (it.text.items.len > 0) {
                const last = it.text.items[it.text.items.len - 1];
                if (last != '\n' and last != ' ') {
                    if (it.text.append(self.app.gpa, '\n')) |_| {
                        added_sep = true;
                    } else |err| {
                        log.warn("voice pre-tool newline append failed: {t}", .{err});
                    }
                }
            }
            if (name_opt) |n| {
                if (it.tools_note.items.len > 0) it.tools_note.appendSlice(self.app.gpa, " · ") catch |err| {
                    log.warn("tools_note sep failed: {t}", .{err});
                };
                const icon: []const u8 = if (std.mem.eql(u8, n, "delegate_async")) "⚡" else "⚙";
                it.tools_note.print(self.app.gpa, "{s} {s}", .{ icon, n }) catch |err| {
                    log.warn("tools_note append failed: {t}", .{err});
                };
            }
        }
        self.app.mu.unlock(self.app.io);
        if (added_sep) {
            self.wf.raw.append(self.app.gpa, '\n') catch |err| {
                log.warn("voice feeder sep align failed: {t}", .{err});
            };
            self.wf.cursor = self.wf.raw.items.len;
        }
    }
};

/// Executes one voice turn end-to-end: parallel screen capture + STT/mood,
/// transcript append, SSE LLM streaming, continuous word-in/frame-out TTS, and cleanup.
pub fn turnWorkerMain(ctx: *TurnCtx) void {
    const app = ctx.app;
    const ep = ctx.epoch;
    defer {
        ctx.clip.deinit(app.gpa);
        if (ctx.preset_text) |pt| app.gpa.free(pt);
        if (ctx.source) |s| app.gpa.free(s);
        if (ctx.task_id) |t| app.gpa.free(t);
        app.gpa.destroy(ctx);
    }

    const is_wakeup = ctx.source != null and std.mem.eql(u8, ctx.source.?, "task");
    var want_screen = false;
    if (!is_wakeup) {
        app.mu.lockUncancelable(app.io);
        want_screen = app.screen_vision;
        app.mu.unlock(app.io);
    }
    var cap_job: ScreenCapJob = .{ .gpa = app.gpa, .io = app.io };
    var cap_thread: ?std.Thread = if (want_screen)
        std.Thread.spawn(.{}, ScreenCapJob.run, .{&cap_job}) catch null
    else
        null;
    defer {
        if (cap_thread) |t| t.join();
        if (cap_job.uri) |u| app.gpa.free(u);
    }

    var stt_ms: ?u64 = null;
    var stt_parsed_opt: ?std.json.Parsed(SttJson) = null;
    defer if (stt_parsed_opt) |p| p.deinit();
    var stt_resp_opt: ?http.HttpResponse = null;
    defer if (stt_resp_opt) |*r| r.deinit(app.gpa);

    const transcript = transcribeOrPreset(ctx, &stt_ms, &stt_resp_opt, &stt_parsed_opt) orelse return;

    const mood_info: ?MoodJson = if (!is_wakeup and stt_parsed_opt != null) stt_parsed_opt.?.value.mood else null;
    const mood_active = isMoodCueActive(mood_info, transcript, ctx.clip.duration_ms);

    var mood_prefixed: ?[]u8 = null;
    defer if (mood_prefixed) |mp| app.gpa.free(mp);
    const user_for_llm: []const u8 = if (mood_active) blk: {
        mood_prefixed = app.gpa.print("[ton vocal: {s}]\n{s}", .{ mood_info.?.coarse, transcript }) catch break :blk transcript;
        break :blk mood_prefixed.?;
    } else transcript;

    var bundled_content: ?[]u8 = null;
    defer if (bundled_content) |bc| app.gpa.free(bc);
    const effective_content: []const u8 = if (!is_wakeup) blk: {
        bundled_content = app.drainAndBundlePendingTasks(user_for_llm);
        break :blk bundled_content orelse user_for_llm;
    } else transcript;

    if (cap_thread) |t| {
        t.join();
        cap_thread = null;
    }

    const prep = appendTurnItems(app, ep, is_wakeup, ctx.clip.duration_ms, stt_ms, cap_job.uri != null, mood_info, mood_active, transcript) orelse return;
    defer app.gpa.free(prep.sid_copy);

    streamTurnAndTts(app, ep, prep.sid_copy, prep.effort_str, prep.assistant_idx, effective_content, cap_job.uri, ctx.source, ctx.task_id);
}

fn transcribeOrPreset(
    ctx: *const TurnCtx,
    stt_ms: *?u64,
    stt_resp_opt: *?http.HttpResponse,
    stt_parsed_opt: *?std.json.Parsed(SttJson),
) ?[]const u8 {
    const app = ctx.app;
    const ep = ctx.epoch;

    const transcript: []const u8 = blk: {
        if (ctx.preset_text) |pt| {
            break :blk std.mem.trim(u8, pt, " \t\r\n");
        }
        const stt_t0 = voice.nowNs(app.io);
        stt_resp_opt.* = http.postAudioWav(app.gpa, app.io, app.endpoint, "/v1/audio/transcriptions?mood=true", ctx.clip.wav, app.lang) catch {
            app.setIdleNoticeIfEpoch(ep, "STT request failed");
            return null;
        };
        stt_ms.* = voice.elapsedMs(app.io, stt_t0);

        if (app.epoch.load(.acquire) != ep or app.quit_flag.load(.acquire)) return null;

        if (stt_resp_opt.*.?.status != 200) {
            var ebuf: [48]u8 = undefined;
            const emsg = std.mem.print(&ebuf, "STT HTTP {d}", .{stt_resp_opt.*.?.status}) catch "STT HTTP error";
            app.setIdleNoticeIfEpoch(ep, emsg);
            return null;
        }

        stt_parsed_opt.* = std.json.parseFromSlice(SttJson, app.gpa, stt_resp_opt.*.?.body, .{ .ignore_unknown_fields = true }) catch {
            app.setIdleNoticeIfEpoch(ep, "bad STT JSON");
            return null;
        };
        break :blk std.mem.trim(u8, stt_parsed_opt.*.?.value.text, " \t\r\n");
    };
    if (transcript.len == 0) {
        app.setIdleNoticeIfEpoch(ep, "empty transcription");
        return null;
    }
    return transcript;
}

fn isMoodCueActive(mood_info: ?MoodJson, transcript: []const u8, duration_ms: u64) bool {
    const m = mood_info orelse return false;
    var wc: usize = 0;
    var it = std.mem.tokenizeAny(u8, transcript, " \t\r\n");
    while (it.next() != null) wc += 1;
    const is_short_utt = duration_ms < 1000 or wc < 3;
    const min_conf: f32 = if (is_short_utt) 0.92 else 0.80;
    return m.confidence >= min_conf and m.coarse.len > 0 and !std.mem.eql(u8, m.coarse, "neutral");
}

const PreparedTurn = struct {
    sid_copy: []u8,
    effort_str: []const u8,
    assistant_idx: usize,
};

fn appendTurnItems(
    app: *VoiceApp,
    ep: u64,
    is_task_wakeup: bool,
    voice_ms: u64,
    stt_ms: ?u64,
    has_screen_img: bool,
    mood_info: ?MoodJson,
    mood_active: bool,
    transcript: []const u8,
) ?PreparedTurn {
    app.mu.lockUncancelable(app.io);
    defer app.mu.unlock(app.io);
    if (app.epoch.load(.acquire) != ep) return null;

    if (!is_task_wakeup) {
        var u_item: tui.TranscriptItem = .{
            .role = .user,
            .voice_ms = voice_ms,
            .stt_ms = stt_ms,
            .has_screen = has_screen_img,
        };
        if (mood_info) |m| {
            const tag = if (m.coarse.len > 0) m.coarse else m.label;
            if (tag.len > 0) {
                const mn = @min(tag.len, u_item.mood_buf.len);
                @memcpy(u_item.mood_buf[0..mn], tag[0..mn]);
                u_item.mood_len = mn;
                const pct_f = std.math.clamp(@round(m.confidence * 100.0), 0.0, 100.0);
                u_item.mood_pct = @intFromFloat(pct_f);
                u_item.mood_active = mood_active;
                var jbuf: [64]u8 = undefined;
                const jmsg = std.mem.print(&jbuf, "mood={s} ({d}%)", .{ tag, u_item.mood_pct }) catch "mood";
                app.setJevStatusLocked(jmsg);
            }
        }
        u_item.text.appendSlice(app.gpa, transcript) catch return null;
        app.items.append(app.gpa, u_item) catch {
            u_item.deinit(app.gpa);
            return null;
        };
    }

    const a_item: tui.TranscriptItem = .{ .role = .assistant };
    app.items.append(app.gpa, a_item) catch return null;
    const assistant_idx = app.items.items.len - 1;
    app.active_assistant_idx = assistant_idx;
    app.state = .thinking;
    const sid_copy = app.gpa.dupe(u8, app.session_id) catch return null;
    return .{
        .sid_copy = sid_copy,
        .effort_str = app.currentThinkingLocked(),
        .assistant_idx = assistant_idx,
    };
}

fn streamTurnAndTts(
    app: *VoiceApp,
    ep: u64,
    sid_copy: []const u8,
    effort_str: []const u8,
    assistant_idx: usize,
    effective_content: []const u8,
    screen_uri: ?[]const u8,
    source: ?[]const u8,
    task_id: ?[]const u8,
) void {
    const turn_start_ns = voice.nowNs(app.io);
    const turn_path = app.gpa.print("/sessions/{s}/turns", .{sid_copy}) catch return;
    defer app.gpa.free(turn_path);
    var img_arr: [1][]const u8 = undefined;
    var imgs_slice: []const []const u8 = &.{};
    if (screen_uri) |u| {
        img_arr[0] = u;
        imgs_slice = &img_arr;
    }
    const req_payload: protocol.TurnRequest = .{
        .content = effective_content,
        .images = imgs_slice,
        .reasoning_effort = effort_str,
        .source = source,
        .task_id = task_id,
    };
    const req_body = std.json.Stringify.valueAlloc(app.gpa, req_payload, .{ .emit_null_optional_fields = false }) catch return;
    defer app.gpa.free(req_body);

    var st: TurnStreamState = .{
        .app = app,
        .epoch = ep,
        .assistant_idx = assistant_idx,
        .turn_start_ns = turn_start_ns,
    };
    defer {
        if (st.live_tts) |lt| lt.joinAndDestroy();
        for (st.chunks.items) |*c| c.deinit(app.gpa);
        st.chunks.deinit(app.gpa);
        st.filtered_buf.deinit(app.gpa);
        st.wf.deinit(app.gpa);
    }

    http.postSseCancelable(
        app.gpa,
        app.io,
        app.endpoint,
        turn_path,
        req_body,
        &app.turn_cancel,
        .{ .ctx = &st, .onJsonLineFn = TurnStreamState.onJsonLine },
    ) catch |err| {
        if (app.epoch.load(.acquire) == ep) {
            app.mu.lockUncancelable(app.io);
            app.setNoticeLocked(switch (err) {
                error.DaemonNotRunning => "tau daemon disconnected",
                else => "LLM stream error",
            });
            app.mu.unlock(app.io);
        }
    };

    if (app.epoch.load(.acquire) == ep and !app.turn_cancel.load(.acquire)) {
        st.flushTagPending();
        st.chunks.clearRetainingCapacity();
        st.wf.finish(app.gpa, &st.chunks) catch |err| {
            log.warn("word feeder finish failed: {t}", .{err});
        };
        for (st.chunks.items) |ch| {
            st.dispatchWordChunk(ch);
        }
        st.chunks.clearRetainingCapacity();
    }
    if (st.live_tts) |lt| {
        lt.joinAndDestroy();
        st.live_tts = null;
    }

    app.mu.lockUncancelable(app.io);
    if (app.epoch.load(.acquire) == ep) {
        app.turn_stream_done = true;
    }
    app.mu.unlock(app.io);
    app.tts_mu.lockUncancelable(app.io);
    app.tts_cond.signal(app.io);
    app.tts_mu.unlock(app.io);
}

/// Long-polls `GET /sessions/:id/events` to deliver background `delegate_async` completions.
pub fn eventsWorkerMain(app: *VoiceApp) void {
    var cursor: u64 = 0;
    while (!app.quit_flag.load(.acquire)) {
        app.mu.lockUncancelable(app.io);
        const sid = app.gpa.dupe(u8, app.session_id) catch {
            app.mu.unlock(app.io);
            return;
        };
        app.mu.unlock(app.io);
        defer app.gpa.free(sid);

        const path = app.gpa.print("/sessions/{s}/events?after={d}&wait_ms=2500", .{ sid, cursor }) catch return;
        defer app.gpa.free(path);

        const EvSink = struct {
            app: *VoiceApp,
            cursor: *u64,

            fn onJsonLine(raw_ctx: *anyopaque, payload: []const u8) void {
                const self: *@This() = @ptrCast(@alignCast(raw_ctx));
                const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.app.gpa, payload, .{
                    .ignore_unknown_fields = true,
                }) catch return;
                defer parsed.deinit();
                const ev = parsed.value;
                self.cursor.* += 1;

                if (ev.type == .task_done) {
                    const summary = ev.text orelse ev.message orelse "tâche terminée";
                    const tid = ev.task_id orelse "task";
                    const status = ev.status orelse "done";
                    self.app.handleTaskDone(tid, status, summary);
                } else if (ev.type == .task_progress) {
                    const msg = ev.text orelse ev.message orelse "";
                    const tid = ev.task_id orelse "task";
                    handleTaskProgress(self.app, tid, msg, ev.notify_parent orelse false);
                }
            }
        };

        var ev_sink: EvSink = .{ .app = app, .cursor = &cursor };
        http.getSseCancelable(
            app.gpa,
            app.io,
            app.endpoint,
            path,
            &app.quit_flag,
            .{ .ctx = &ev_sink, .onJsonLineFn = EvSink.onJsonLine },
        ) catch {
            app.io.sleep(.fromMilliseconds(400), .awake) catch |err| {
                log.warn("events worker backoff sleep interrupted: {t}", .{err});
            };
        };
    }
}

const DaemonTelemetryJson = struct {
    ok: bool = false,
    active_slots: u32 = 0,
    max_slots: u32 = 0,
    queued_requests: u32 = 0,
    running_tasks: u32 = 0,
    decode_tps: f64 = 0.0,
    prefill_tps: f64 = 0.0,
    vram_used_mib: u64 = 0,
    vram_total_mib: u64 = 0,
    vram_ceiling_mib: u64 = 0,
    moe_vram_mib: u64 = 0,
    moe_host_mib: u64 = 0,
    moe_resident_pct: f64 = 0.0,
    kv_vram_mib: u64 = 0,
    kv_host_mib: u64 = 0,
    vis_vram_mib: u64 = 0,
    stt_vram_mib: u64 = 0,
    tts_vram_mib: u64 = 0,
    jev_vram_mib: u64 = 0,
    img_vram_mib: u64 = 0,
    aux_vram_mib: u64 = 0,
    aux_pinned_mib: u64 = 0,
    ram_used_mib: u64 = 0,
    ram_total_mib: u64 = 0,
};

/// Polls `GET /llm/telemetry` on `tau daemon` every 350 ms to refresh aggregated
/// multi-agent prefill/decode tok/s, working agent count, and atomic VRAM/RAM breakdown.
pub fn statsWorkerMain(app: *VoiceApp) void {
    while (!app.quit_flag.load(.acquire)) {
        if (http.requestJson(app.gpa, app.io, app.endpoint, "GET", "/llm/telemetry", null)) |*r_const| {
            var r = r_const.*;
            defer r.deinit(app.gpa);
            if (r.status == 200) {
                if (std.json.parseFromSlice(DaemonTelemetryJson, app.gpa, r.body, .{ .ignore_unknown_fields = true })) |parsed| {
                    defer parsed.deinit();
                    const v = parsed.value;
                    app.mu.lockUncancelable(app.io);
                    app.llm_telemetry = .{
                        .connected = v.ok,
                        .active_slots = v.active_slots,
                        .max_slots = v.max_slots,
                        .queued_requests = v.queued_requests,
                        .running_tasks = v.running_tasks,
                        .decode_tps = v.decode_tps,
                        .prefill_tps = v.prefill_tps,
                        .vram_used_mib = v.vram_used_mib,
                        .vram_total_mib = v.vram_total_mib,
                        .vram_ceiling_mib = v.vram_ceiling_mib,
                        .moe_vram_mib = v.moe_vram_mib,
                        .moe_host_mib = v.moe_host_mib,
                        .moe_resident_pct = v.moe_resident_pct,
                        .kv_vram_mib = v.kv_vram_mib,
                        .kv_host_mib = v.kv_host_mib,
                        .vis_vram_mib = v.vis_vram_mib,
                        .stt_vram_mib = v.stt_vram_mib,
                        .tts_vram_mib = v.tts_vram_mib,
                        .jev_vram_mib = v.jev_vram_mib,
                        .img_vram_mib = v.img_vram_mib,
                        .aux_vram_mib = v.aux_vram_mib,
                        .aux_pinned_mib = v.aux_pinned_mib,
                        .ram_used_mib = v.ram_used_mib,
                        .ram_total_mib = v.ram_total_mib,
                    };
                    app.active_tasks = v.running_tasks;
                    app.mu.unlock(app.io);
                } else |err| {
                    log.debug("voice telemetry JSON parse failed: {t}", .{err});
                }
            }
        } else |err| {
            log.debug("voice telemetry poll failed: {t}", .{err});
        }

        app.io.sleep(.fromMilliseconds(200), .awake) catch break;
    }
}

fn handleTaskProgress(app: *VoiceApp, tid: []const u8, msg: []const u8, notify_parent: bool) void {
    if (msg.len == 0) return;
    var cur_state: voice.tui.VoiceState = .idle;
    app.mu.lockUncancelable(app.io);
    cur_state = app.state;
    var item: voice.tui.TranscriptItem = .{ .role = .system };
    item.text.print(app.gpa, "⏳ [{s}] {s}", .{ tid, msg }) catch |err| {
        log.warn("async progress append failed: {t}", .{err});
    };
    app.items.append(app.gpa, item) catch {
        item.deinit(app.gpa);
        app.mu.unlock(app.io);
        return;
    };
    var nbuf: [64]u8 = undefined;
    const clip = msg[0..@min(msg.len, 42)];
    const nmsg = std.mem.print(&nbuf, "⏳ {s}: {s}", .{ tid, clip }) catch "⏳ task progress";
    app.setNoticeLocked(nmsg);
    if (notify_parent and cur_state == .recording) {
        app.pending_task_notes.print(app.gpa, "[preliminary report from running task {s}]\n{s}\n", .{ tid, msg }) catch |err| {
            log.warn("progress pending note append failed: {t}", .{err});
        };
        app.mu.unlock(app.io);
        return;
    }
    app.mu.unlock(app.io);

    if (!notify_parent) return;
    if (cur_state == .speaking or cur_state == .thinking) return;

    const wakeup_body = app.gpa.print(
        "[preliminary report from running background task {s} — share this update concisely in your own voice; the task is still running, do not re-delegate]\n{s}",
        .{ tid, msg },
    ) catch return;
    const empty_wav = app.gpa.alloc(u8, 0) catch {
        app.gpa.free(wakeup_body);
        return;
    };
    const src_dup = app.gpa.dupe(u8, "task_progress") catch {
        app.gpa.free(empty_wav);
        app.gpa.free(wakeup_body);
        return;
    };
    const tid_dup = app.gpa.dupe(u8, tid) catch {
        app.gpa.free(src_dup);
        app.gpa.free(empty_wav);
        app.gpa.free(wakeup_body);
        return;
    };
    app.launchTurnWorker(.{
        .wav = empty_wav,
        .duration_ms = 0,
        .has_speech = true,
    }, wakeup_body, src_dup, tid_dup);
}
