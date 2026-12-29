//! End-to-end WebSocket integration tests for `#90`:
//! - `replay` after an answer, after a cut answer, during an answer, and in a new thread (0 nodes added, LLM not called).
//! - `attach` one-shot pictures on spoken turns (replace, clear, 1st turn only, private RAM-only, oversize error keeps line open).
//! - Background task voice announcements: during silence, during user speech (user first), during an answer (waits),
//!   with `announce: false` (suppressed), and two clients on the session (said once).

const std = @import("std");
const store = @import("store");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const ws_test = @import("voice_ws_test.zig");

const Allocator = std.mem.Allocator;

const tiny_png_uri = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";

const RecordedPrompt = struct {
    content: []u8,
    image_count: usize,

    fn deinit(self: *RecordedPrompt, gpa: Allocator) void {
        gpa.free(self.content);
    }
};

const ScriptedLlm = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    calls: std.ArrayList(RecordedPrompt) = .empty,
    next_reply: []const u8 = "Bonjour, voici ma reponse complete.",
    task_reply: []const u8 = "La tache de fond est terminee.",

    fn deinit(self: *ScriptedLlm) void {
        for (self.calls.items) |*c| c.deinit(self.gpa);
        self.calls.deinit(self.gpa);
    }

    fn callCount(self: *ScriptedLlm) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.calls.items.len;
    }

    fn client(self: *ScriptedLlm) llm.Client {
        return .{ .ctx = self, .completeStreamFn = completeStream };
    }

    fn completeStream(
        raw: *anyopaque,
        gpa: Allocator,
        req: llm.ChatRequest,
        sink: ?llm.DeltaSink,
        _: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        var last_user: []const u8 = "";
        var last_imgs: usize = 0;
        var i = req.nodes.len;
        while (i > 0) {
            i -= 1;
            if (req.nodes[i].kind == .user) {
                last_user = req.nodes[i].content orelse "";
                last_imgs = req.nodes[i].images.len;
                break;
            }
        }
        const is_task = std.mem.find(u8, last_user, "[async task ") != null;
        self.mu.lockUncancelable(self.io);
        const dup = self.gpa.dupe(u8, last_user) catch {
            self.mu.unlock(self.io);
            return error.OutOfMemory;
        };
        self.calls.append(self.gpa, .{ .content = dup, .image_count = last_imgs }) catch {
            self.gpa.free(dup);
            self.mu.unlock(self.io);
            return error.OutOfMemory;
        };
        const reply = if (is_task) self.task_reply else self.next_reply;
        self.mu.unlock(self.io);

        if (sink) |s| s.onContentFn(s.ctx, reply);
        return .{
            .content = try gpa.dupe(u8, reply),
            .reasoning = try gpa.dupe(u8, ""),
            .tool_calls = try gpa.alloc(llm.CompletionResult.OwnedToolCall, 0),
            .prompt_tokens = 12,
            .completion_tokens = 8,
        };
    }
};

fn sendSpeechPcm(client: *ws_test.WsTestClient, n_frames: usize) !void {
    // 20 ms 16 kHz mono PCM16 sine-like loud speech frame (640 bytes).
    var frame: [640]u8 = undefined;
    var s: usize = 0;
    while (s < 320) : (s += 1) {
        const val: i16 = if ((s / 8) % 2 == 0) 9000 else -9000;
        std.mem.writeInt(i16, frame[s * 2 ..][0..2], val, .little);
    }
    for (0..n_frames) |_| {
        try client.sendBinary(&frame);
    }
}

fn readUntilTextContains(
    gpa: Allocator,
    client: *ws_test.WsTestClient,
    needle: []const u8,
    max_frames: usize,
) ![]u8 {
    for (0..max_frames) |_| {
        var f = try client.readFrame(gpa);
        if (f.opcode == 0x1 and std.mem.find(u8, f.payload, needle) != null) {
            return f.payload;
        }
        f.deinit(gpa);
    }
    return error.ExpectedFrameNotFound;
}

const TurnCollect = struct {
    saw_speaking: bool = false,
    saw_say: bool = false,
    saw_cut: bool = false,
    saw_idle: bool = false,
    pcm_bytes: usize = 0,
};

fn drainSpeechWithPlayed(
    gpa: Allocator,
    client: *ws_test.WsTestClient,
    played_ms: u64,
    max_frames: usize,
) !TurnCollect {
    return drainSpeechWithPlayedOpts(gpa, client, played_ms, max_frames, false);
}

fn drainSpeechWithPlayedOpts(
    gpa: Allocator,
    client: *ws_test.WsTestClient,
    played_ms: u64,
    max_frames: usize,
    already_speaking: bool,
) !TurnCollect {
    var out: TurnCollect = .{ .saw_speaking = already_speaking };
    var sent_played = false;
    for (0..max_frames) |_| {
        var f = try client.readFrame(gpa);
        defer f.deinit(gpa);
        if (f.opcode == 0x2) {
            out.pcm_bytes += f.payload.len;
            if (!sent_played and out.pcm_bytes > 0) {
                sent_played = true;
                var pbuf: [64]u8 = undefined;
                const pmsg = try std.mem.print(&pbuf, "{{\"type\":\"played\",\"ms\":{d}}}", .{played_ms});
                try client.sendText(pmsg);
            }
        } else if (f.opcode == 0x1) {
            if (std.mem.find(u8, f.payload, "\"state\":\"speaking\"") != null) out.saw_speaking = true;
            if (std.mem.find(u8, f.payload, "\"type\":\"say\"") != null) out.saw_say = true;
            if (std.mem.find(u8, f.payload, "\"type\":\"cut\"") != null) out.saw_cut = true;
            if (std.mem.find(u8, f.payload, "\"state\":\"idle\"") != null and (out.saw_speaking or out.saw_cut)) {
                out.saw_idle = true;
                return out;
            }
        }
    }
    return out;
}

fn countAllNodes(d: *daemon_mod.Daemon, sid: []const u8) !usize {
    var all = try d.engine.store.loadAllNodes(sid);
    defer all.deinit();
    return all.nodes.len;
}

test "#90.1: replay in new thread, after answer, after cut answer, and during answer without adding nodes or calling LLM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const mock_audio = try ws_test.MockNeutrinoAudio.start(io);
    mock_audio.models_cold = false;
    mock_audio.tts_duration_ms = 200;
    const audio_th = try std.Thread.spawn(.{}, ws_test.MockNeutrinoAudio.runLoop, .{mock_audio});
    defer mock_audio.stopAndDestroy(audio_th);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const audio_url = try gpa.print("http://127.0.0.1:{d}", .{mock_audio.port()});
    defer gpa.free(audio_url);

    var llm_mock: ScriptedLlm = .{ .gpa = gpa, .io = io };
    defer llm_mock.deinit();

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir,
        .neutrino_url = audio_url,
        .llm_override = llm_mock.client(),
    });
    defer d.deinit();
    const d_port = d.server.socket.address.getPort();
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }

    const sid = try d.engine.store.createSession(tmp_abs, "mock", "sys");
    defer gpa.free(sid);

    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);
    var client = try ws_test.WsTestClient.connect(io, d_port, ws_path);
    defer client.close();

    try client.sendText("{\"type\":\"start\",\"voice\":\"camille\",\"lang\":\"fr\",\"hands_free\":false}");
    const r0 = try readUntilTextContains(gpa, &client, "\"state\":\"idle\"", 10);
    gpa.free(r0);

    // 1. New thread (no answer yet): `replay` -> `error` with `nothing_to_replay`, node count unchanged.
    const nodes_initial = try countAllNodes(&d, sid);
    try client.sendText("{\"type\":\"replay\"}");
    const err_none = try readUntilTextContains(gpa, &client, "\"code\":\"nothing_to_replay\"", 10);
    gpa.free(err_none);
    try std.testing.expectEqual(nodes_initial, try countAllNodes(&d, sid));
    try std.testing.expectEqual(@as(usize, 0), llm_mock.callCount());

    // 2. Complete one spoken turn, then `replay` in a switched voice -> state/say/pcm/played/idle, 0 LLM calls, 0 new nodes!
    try client.sendText("{\"type\":\"talk\",\"on\":true}");
    const ls1 = try readUntilTextContains(gpa, &client, "\"state\":\"listening\"", 10);
    gpa.free(ls1);
    try sendSpeechPcm(&client, 12);
    try client.sendText("{\"type\":\"talk\",\"on\":false}");
    const t1 = try drainSpeechWithPlayed(gpa, &client, 500, 64);
    try std.testing.expect(t1.saw_speaking and t1.saw_say and t1.saw_idle and t1.pcm_bytes > 0);

    const nodes_after_t1 = try countAllNodes(&d, sid);
    const llm_after_t1 = llm_mock.callCount();

    try client.sendText("{\"type\":\"start\",\"voice\":\"elise\"}");
    const r_voice = try readUntilTextContains(gpa, &client, "\"type\":\"ready\"", 10);
    try std.testing.expect(std.mem.find(u8, r_voice, "\"voice\":\"elise\"") != null);
    gpa.free(r_voice);

    try client.sendText("{\"type\":\"replay\"}");
    const rep1 = try drainSpeechWithPlayed(gpa, &client, 500, 64);
    try std.testing.expect(rep1.saw_speaking and rep1.saw_say and rep1.saw_idle and rep1.pcm_bytes > 0);
    try std.testing.expectEqual(nodes_after_t1, try countAllNodes(&d, sid));
    try std.testing.expectEqual(llm_after_t1, llm_mock.callCount());

    // 3. After an answer that was cut -> `replay` still speaks the full answer, and cutting replay adds 0 nodes!
    mock_audio.mu.lockUncancelable(io);
    mock_audio.tts_duration_ms = 1200;
    mock_audio.hold_tts_ms = 250;
    mock_audio.mu.unlock(io);

    try client.sendText("{\"type\":\"talk\",\"on\":true}");
    const ls2 = try readUntilTextContains(gpa, &client, "\"state\":\"listening\"", 10);
    gpa.free(ls2);
    try sendSpeechPcm(&client, 12);
    try client.sendText("{\"type\":\"talk\",\"on\":false}");
    const sp2 = try readUntilTextContains(gpa, &client, "\"state\":\"speaking\"", 32);
    gpa.free(sp2);
    try client.sendText("{\"type\":\"stop\"}");
    const cut_f = try readUntilTextContains(gpa, &client, "\"type\":\"cut\"", 32);
    gpa.free(cut_f);
    const idle_cut = try readUntilTextContains(gpa, &client, "\"state\":\"idle\"", 32);
    gpa.free(idle_cut);

    const nodes_after_cut = try countAllNodes(&d, sid);
    const llm_after_cut = llm_mock.callCount();

    try client.sendText("{\"type\":\"replay\"}");
    const rep_sp = try readUntilTextContains(gpa, &client, "\"state\":\"speaking\"", 32);
    gpa.free(rep_sp);
    try client.sendText("{\"type\":\"stop\"}");
    const rep_cut = try readUntilTextContains(gpa, &client, "\"type\":\"cut\"", 32);
    gpa.free(rep_cut);
    const rep_idle = try readUntilTextContains(gpa, &client, "\"state\":\"idle\"", 32);
    gpa.free(rep_idle);
    try std.testing.expectEqual(nodes_after_cut, try countAllNodes(&d, sid));
    try std.testing.expectEqual(llm_after_cut, llm_mock.callCount());

    // 4. `replay` DURING an active answer -> stops active answer first (`cut`), then replays it!
    try client.sendText("{\"type\":\"talk\",\"on\":true}");
    const ls3 = try readUntilTextContains(gpa, &client, "\"state\":\"listening\"", 10);
    gpa.free(ls3);
    try sendSpeechPcm(&client, 12);
    try client.sendText("{\"type\":\"talk\",\"on\":false}");
    const sp3 = try readUntilTextContains(gpa, &client, "\"state\":\"speaking\"", 32);
    gpa.free(sp3);
    const nodes_during = try countAllNodes(&d, sid);
    const llm_during = llm_mock.callCount();

    mock_audio.mu.lockUncancelable(io);
    mock_audio.tts_duration_ms = 200;
    mock_audio.hold_tts_ms = 0;
    mock_audio.mu.unlock(io);

    try client.sendText("{\"type\":\"replay\"}");
    const dur_cut = try readUntilTextContains(gpa, &client, "\"type\":\"cut\"", 32);
    gpa.free(dur_cut);
    const rep_dur = try drainSpeechWithPlayed(gpa, &client, 500, 64);
    try std.testing.expect(rep_dur.saw_speaking and rep_dur.saw_say and rep_dur.saw_idle and rep_dur.pcm_bytes > 0);
    try std.testing.expectEqual(nodes_during, try countAllNodes(&d, sid));
    try std.testing.expectEqual(llm_during, llm_mock.callCount());
}

test "#90.2: attach joins picture to first spoken turn only, replaces/clears, handles oversize while staying open, and keeps private sessions RAM-only" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const mock_audio = try ws_test.MockNeutrinoAudio.start(io);
    mock_audio.models_cold = false;
    mock_audio.tts_duration_ms = 150;
    const audio_th = try std.Thread.spawn(.{}, ws_test.MockNeutrinoAudio.runLoop, .{mock_audio});
    defer mock_audio.stopAndDestroy(audio_th);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const audio_url = try gpa.print("http://127.0.0.1:{d}", .{mock_audio.port()});
    defer gpa.free(audio_url);

    var llm_mock: ScriptedLlm = .{ .gpa = gpa, .io = io };
    defer llm_mock.deinit();

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir,
        .neutrino_url = audio_url,
        .llm_override = llm_mock.client(),
        .voice_max_message_bytes = 4096,
    });
    defer d.deinit();
    const d_port = d.server.socket.address.getPort();
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }

    const sid = try d.engine.store.createSession(tmp_abs, "mock", "sys");
    defer gpa.free(sid);

    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);
    var client = try ws_test.WsTestClient.connect(io, d_port, ws_path);
    defer client.close();

    try client.sendText("{\"type\":\"start\",\"voice\":\"camille\",\"lang\":\"fr\",\"hands_free\":false}");
    const r0 = try readUntilTextContains(gpa, &client, "\"state\":\"idle\"", 10);
    gpa.free(r0);

    // 1. Replace & clear semantics.
    const att2 = try gpa.print("{{\"type\":\"attach\",\"images\":[\"{s}\",\"{s}\"]}}", .{ tiny_png_uri, tiny_png_uri });
    defer gpa.free(att2);
    try client.sendText(att2);
    const ack2 = try readUntilTextContains(gpa, &client, "\"type\":\"attached\"", 10);
    try std.testing.expect(std.mem.find(u8, ack2, "\"count\":2") != null);
    gpa.free(ack2);

    try client.sendText("{\"type\":\"attach\",\"images\":[]}");
    const ack0 = try readUntilTextContains(gpa, &client, "\"type\":\"attached\"", 10);
    try std.testing.expect(std.mem.find(u8, ack0, "\"count\":0") != null);
    gpa.free(ack0);

    // 2. Oversized image (> 4096 bytes) -> error returned AND connection stays open!
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    try big.appendSlice(gpa, "{\"type\":\"attach\",\"images\":[\"data:image/png;base64,");
    for (0..5000) |_| try big.append(gpa, 'A');
    try big.appendSlice(gpa, "\"]}");
    try client.sendText(big.items);
    const err_big = try readUntilTextContains(gpa, &client, "\"code\":\"image_too_large\"", 10);
    gpa.free(err_big);

    // Line is STILL open: attach 1 valid PNG.
    const att1 = try gpa.print("{{\"type\":\"attach\",\"images\":[\"{s}\"]}}", .{tiny_png_uri});
    defer gpa.free(att1);
    try client.sendText(att1);
    const ack1 = try readUntilTextContains(gpa, &client, "\"type\":\"attached\"", 10);
    try std.testing.expect(std.mem.find(u8, ack1, "\"count\":1") != null);
    gpa.free(ack1);

    // 3. Spoken Turn 1 receives the picture; Spoken Turn 2 does NOT.
    try client.sendText("{\"type\":\"talk\",\"on\":true}");
    const l1 = try readUntilTextContains(gpa, &client, "\"state\":\"listening\"", 10);
    gpa.free(l1);
    try sendSpeechPcm(&client, 12);
    try client.sendText("{\"type\":\"talk\",\"on\":false}");
    const c1 = try drainSpeechWithPlayed(gpa, &client, 500, 64);
    try std.testing.expect(c1.saw_idle);

    try client.sendText("{\"type\":\"talk\",\"on\":true}");
    const l2 = try readUntilTextContains(gpa, &client, "\"state\":\"listening\"", 10);
    gpa.free(l2);
    try sendSpeechPcm(&client, 12);
    try client.sendText("{\"type\":\"talk\",\"on\":false}");
    const c2 = try drainSpeechWithPlayed(gpa, &client, 500, 64);
    try std.testing.expect(c2.saw_idle);

    try std.testing.expectEqual(@as(usize, 2), llm_mock.calls.items.len);
    try std.testing.expectEqual(@as(usize, 1), llm_mock.calls.items[0].image_count);
    try std.testing.expectEqual(@as(usize, 0), llm_mock.calls.items[1].image_count);

    // Picture stored in thread as sidecar `media:...` on first user node only.
    var lin = try d.engine.store.linearizeHead(sid);
    defer lin.deinit();
    var user_idx: usize = 0;
    for (lin.nodes) |n| {
        if (n.kind != .user) continue;
        if (user_idx == 0) {
            try std.testing.expectEqual(@as(usize, 1), n.images.len);
            try std.testing.expect(store.media.isMediaRef(n.images[0]));
        } else {
            try std.testing.expectEqual(@as(usize, 0), n.images.len);
        }
        user_idx += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), user_idx);

    // 4. Private session (`p-*`): picture works in RAM, NEVER persisted on disk!
    const priv_sid = try d.engine.store.createSessionOpts(tmp_abs, "mock", "sys", &.{}, true);
    defer gpa.free(priv_sid);
    const pws_path = try gpa.print("/sessions/{s}/voice", .{priv_sid});
    defer gpa.free(pws_path);
    var pclient = try ws_test.WsTestClient.connect(io, d_port, pws_path);
    defer pclient.close();
    try pclient.sendText("{\"type\":\"start\",\"voice\":\"camille\",\"lang\":\"fr\",\"hands_free\":false}");
    const pr0 = try readUntilTextContains(gpa, &pclient, "\"state\":\"idle\"", 10);
    gpa.free(pr0);
    try pclient.sendText(att1);
    const pack1 = try readUntilTextContains(gpa, &pclient, "\"count\":1", 10);
    gpa.free(pack1);
    try pclient.sendText("{\"type\":\"talk\",\"on\":true}");
    const pl1 = try readUntilTextContains(gpa, &pclient, "\"state\":\"listening\"", 10);
    gpa.free(pl1);
    try sendSpeechPcm(&pclient, 12);
    try pclient.sendText("{\"type\":\"talk\",\"on\":false}");
    const pc1 = try drainSpeechWithPlayed(gpa, &pclient, 500, 64);
    try std.testing.expect(pc1.saw_idle);

    const priv_mdir = try store.media.mediaDirPathAlloc(gpa, sess_dir, priv_sid);
    defer gpa.free(priv_mdir);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(io, priv_mdir, .{}));
}

test "#90.3: background task announced during silence, deferred during user speech & answer, suppressed by announce:false, and said once with two clients" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const mock_audio = try ws_test.MockNeutrinoAudio.start(io);
    mock_audio.models_cold = false;
    mock_audio.tts_duration_ms = 180;
    const audio_th = try std.Thread.spawn(.{}, ws_test.MockNeutrinoAudio.runLoop, .{mock_audio});
    defer mock_audio.stopAndDestroy(audio_th);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const audio_url = try gpa.print("http://127.0.0.1:{d}", .{mock_audio.port()});
    defer gpa.free(audio_url);

    var llm_mock: ScriptedLlm = .{ .gpa = gpa, .io = io };
    defer llm_mock.deinit();

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir,
        .neutrino_url = audio_url,
        .llm_override = llm_mock.client(),
    });
    defer d.deinit();
    const d_port = d.server.socket.address.getPort();
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
    }

    const sid = try d.engine.store.createSession(tmp_abs, "mock", "sys");
    defer gpa.free(sid);

    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);
    var client = try ws_test.WsTestClient.connect(io, d_port, ws_path);
    defer client.close();

    try client.sendText("{\"type\":\"start\",\"voice\":\"camille\",\"lang\":\"fr\",\"hands_free\":false}");
    const r0 = try readUntilTextContains(gpa, &client, "\"state\":\"idle\"", 10);
    gpa.free(r0);

    // 1. Task ends during silence -> announced aloud immediately!
    d.voice_hub.notifyTaskDone(io, sid, "t-silence", "done", "Build succeeded.");
    const ann1 = try drainSpeechWithPlayed(gpa, &client, 500, 64);
    try std.testing.expect(ann1.saw_speaking and ann1.saw_say and ann1.saw_idle and ann1.pcm_bytes > 0);
    try std.testing.expectEqual(@as(usize, 1), llm_mock.callCount());
    try std.testing.expect(std.mem.find(u8, llm_mock.calls.items[0].content, "t-silence") != null);

    // 2. Task ends during the user's words (`talk: true`) -> user goes FIRST, then task is announced!
    try client.sendText("{\"type\":\"talk\",\"on\":true}");
    const ls_u = try readUntilTextContains(gpa, &client, "\"state\":\"listening\"", 10);
    gpa.free(ls_u);
    try sendSpeechPcm(&client, 8);
    d.voice_hub.notifyTaskDone(io, sid, "t-during-user", "done", "Tests green.");
    io.sleep(.fromMilliseconds(80), .awake) catch {};
    // Task MUST NOT have fired while user was speaking!
    try std.testing.expectEqual(@as(usize, 1), llm_mock.callCount());

    // User finishes speaking -> user's turn runs FIRST (call #1), then task announcement runs (call #2)!
    try client.sendText("{\"type\":\"talk\",\"on\":false}");
    const u_done = try drainSpeechWithPlayed(gpa, &client, 500, 64);
    try std.testing.expect(u_done.saw_idle);
    const ann2 = try drainSpeechWithPlayed(gpa, &client, 500, 64);
    try std.testing.expect(ann2.saw_speaking and ann2.saw_idle);

    try std.testing.expectEqual(@as(usize, 3), llm_mock.callCount());
    try std.testing.expect(std.mem.find(u8, llm_mock.calls.items[1].content, "[async task ") == null);
    try std.testing.expect(std.mem.find(u8, llm_mock.calls.items[2].content, "t-during-user") != null);

    // 3. Task ends during an active answer -> waits until current answer finishes (no `cut`), then announces!
    mock_audio.mu.lockUncancelable(io);
    mock_audio.hold_tts_ms = 200;
    mock_audio.mu.unlock(io);
    try client.sendText("{\"type\":\"talk\",\"on\":true}");
    const ls_a = try readUntilTextContains(gpa, &client, "\"state\":\"listening\"", 10);
    gpa.free(ls_a);
    try sendSpeechPcm(&client, 10);
    try client.sendText("{\"type\":\"talk\",\"on\":false}");
    const sp_a = try readUntilTextContains(gpa, &client, "\"state\":\"speaking\"", 32);
    gpa.free(sp_a);
    d.voice_hub.notifyTaskDone(io, sid, "t-during-answer", "done", "Deploy finished.");
    // Drain current answer (must NOT cut!), then drain the queued announcement!
    const a_done = try drainSpeechWithPlayedOpts(gpa, &client, 500, 64, true);
    try std.testing.expect(!a_done.saw_cut);
    try std.testing.expect(a_done.saw_idle);
    mock_audio.mu.lockUncancelable(io);
    mock_audio.hold_tts_ms = 0;
    mock_audio.mu.unlock(io);
    const ann3 = try drainSpeechWithPlayed(gpa, &client, 500, 64);
    try std.testing.expect(ann3.saw_speaking and ann3.saw_idle);
    try std.testing.expectEqual(@as(usize, 5), llm_mock.callCount());
    try std.testing.expect(std.mem.find(u8, llm_mock.calls.items[4].content, "t-during-answer") != null);

    // 4. `"announce": false` suppresses task announcements!
    try client.sendText("{\"type\":\"start\",\"announce\":false}");
    const r_off = try readUntilTextContains(gpa, &client, "\"type\":\"ready\"", 10);
    gpa.free(r_off);
    d.voice_hub.notifyTaskDone(io, sid, "t-muted", "done", "Silent task.");
    io.sleep(.fromMilliseconds(120), .awake) catch {};
    try std.testing.expectEqual(@as(usize, 5), llm_mock.callCount());

    // 5. Two voice clients on the same session: newer client takes over cleanly -> task is said ONCE!
    var client2 = try ws_test.WsTestClient.connect(io, d_port, ws_path);
    defer client2.close();
    const replaced_f = try readUntilTextContains(gpa, &client, "\"code\":\"replaced\"", 10);
    gpa.free(replaced_f);
    try client2.sendText("{\"type\":\"start\",\"voice\":\"camille\",\"lang\":\"fr\",\"hands_free\":false,\"announce\":true}");
    const r2 = try readUntilTextContains(gpa, &client2, "\"state\":\"idle\"", 10);
    gpa.free(r2);

    d.voice_hub.notifyTaskDone(io, sid, "t-two-clients", "done", "Single announcement.");
    const ann4 = try drainSpeechWithPlayed(gpa, &client2, 500, 64);
    try std.testing.expect(ann4.saw_speaking and ann4.saw_idle);
    io.sleep(.fromMilliseconds(80), .awake) catch {};
    try std.testing.expectEqual(@as(usize, 6), llm_mock.callCount());
    try std.testing.expect(std.mem.find(u8, llm_mock.calls.items[5].content, "t-two-clients") != null);

    // 6. Full TaskManager lifecycle hook end-to-end (real spawned background task -> voice announcement, zero deadlock).
    const real_tid = try d.engine.tasks.spawn(&d.engine, sid, "check status", null, "low", 2, llm_mock.client());
    defer gpa.free(real_tid);
    const ann_real = try drainSpeechWithPlayed(gpa, &client2, 500, 64);
    try std.testing.expect(ann_real.saw_speaking and ann_real.saw_idle);
    var found_real_task = false;
    llm_mock.mu.lockUncancelable(io);
    for (llm_mock.calls.items) |c| {
        if (std.mem.find(u8, c.content, real_tid) != null) found_real_task = true;
    }
    llm_mock.mu.unlock(io);
    try std.testing.expect(found_real_task);
}
