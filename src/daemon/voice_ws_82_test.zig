//! End-to-end WebSocket + HTTP integration tests for `#82`:
//! - Spoken turns on `GET /sessions/:id/voice` attach `voice.voices.spoken_turn_note`
//!   via `TurnRequest.note` (not system prompt, not user `content`).
//! - Subsequent written turns (`POST /sessions/:id/turns`) in the same thread carry NO
//!   spoken note and preserve an identical prefix (KV cache stability).
//! - Sessions that already carry a spoken persona (`mode: "voice"` or
//!   `default_voice_persona` system prompt) do NOT get the note duplicated.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const voice = @import("voice");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");
const ws_test = @import("voice_ws_test.zig");

const Allocator = std.mem.Allocator;

const CapturedReq = struct {
    body: []u8,
    system_prompt: []u8,
    last_user_content: []u8,
    last_user_note: ?[]u8,

    fn deinit(self: *CapturedReq, gpa: Allocator) void {
        gpa.free(self.body);
        gpa.free(self.system_prompt);
        gpa.free(self.last_user_content);
        if (self.last_user_note) |n| gpa.free(n);
    }
};

const NoteInspectLlm = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    reqs: std.ArrayList(CapturedReq) = .empty,

    fn deinit(self: *NoteInspectLlm) void {
        for (self.reqs.items) |*r| r.deinit(self.gpa);
        self.reqs.deinit(self.gpa);
    }

    fn complete(
        self: *NoteInspectLlm,
        gpa: Allocator,
        req: llm.ChatRequest,
        sink: ?llm.DeltaSink,
        _: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        var body_buf: std.ArrayList(u8) = .empty;
        defer body_buf.deinit(gpa);
        llm.encodeChatRequestBody(gpa, &body_buf, req) catch return error.OutOfMemory;

        var sys_txt: []const u8 = "";
        var last_user_txt: []const u8 = "";
        var last_user_note: ?[]const u8 = null;
        for (req.nodes) |n| {
            if (n.kind == .system and sys_txt.len == 0) sys_txt = n.content orelse "";
            if (n.kind == .user) {
                last_user_txt = n.content orelse "";
                last_user_note = n.note;
            }
        }

        const cap: CapturedReq = .{
            .body = self.gpa.dupe(u8, body_buf.items) catch return error.OutOfMemory,
            .system_prompt = self.gpa.dupe(u8, sys_txt) catch return error.OutOfMemory,
            .last_user_content = self.gpa.dupe(u8, last_user_txt) catch return error.OutOfMemory,
            .last_user_note = if (last_user_note) |nt| (self.gpa.dupe(u8, nt) catch return error.OutOfMemory) else null,
        };
        self.mu.lockUncancelable(self.io);
        self.reqs.append(self.gpa, cap) catch {
            self.mu.unlock(self.io);
            var c = cap;
            c.deinit(self.gpa);
            return error.OutOfMemory;
        };
        self.mu.unlock(self.io);

        const reply = "Je n'ai pas accès aux outils ici.";
        if (sink) |s| s.onContentFn(s.ctx, reply);
        return llm.mock.textResult(gpa, reply) catch return error.OutOfMemory;
    }
};

fn createSession(gpa: Allocator, io: std.Io, port: u16, body: []const u8) ![]u8 {
    const req = try gpa.print(
        "POST /sessions HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer gpa.free(req);
    const raw = try ws_test.sendHttpSimple(gpa, io, port, req);
    defer gpa.free(raw);
    const parsed = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(raw).?, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    return try gpa.dupe(u8, parsed.value.id);
}

fn readUntilText(ws: *ws_test.WsTestClient, gpa: Allocator, needle: []const u8) ![]u8 {
    var sent_played = false;
    while (true) {
        var fr = try ws.readFrame(gpa);
        if (fr.opcode == 0x2 and !sent_played) {
            sent_played = true;
            ws.sendText("{\"type\":\"played\",\"ms\":10000}") catch |err| {
                std.log.scoped(.voice).debug("test played ack ignored: {t}", .{err});
            };
        }
        if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, needle) != null) {
            return fr.payload;
        }
        fr.deinit(gpa);
    }
}

fn runOneSpokenTurn(ws: *ws_test.WsTestClient, gpa: Allocator) !void {
    const voiced = ws_test.makeVoicedBytes();
    try ws.sendText("{\"type\":\"talk\",\"on\":true}");
    for (0..15) |_| try ws.sendBinary(&voiced);
    try ws.sendText("{\"type\":\"talk\",\"on\":false}");
    const idle = try readUntilText(ws, gpa, "\"state\":\"idle\"");
    gpa.free(idle);
}

test "#82: spoken WS turn attaches spoken note without mutating system prompt or user content; written turn & voice-persona sessions omit it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sess_dir = try gpa.print(".zig-cache/tmp/{s}/sessions", .{tmp.sub_path});
    defer gpa.free(sess_dir);

    var mock_audio = try ws_test.MockNeutrinoAudio.start(io);
    mock_audio.models_cold = false;
    mock_audio.tts_duration_ms = 100;
    mock_audio.stt_text = "lance la commande ls dans mon dossier personnel";
    const audio_th = try std.Thread.spawn(.{}, ws_test.MockNeutrinoAudio.runLoop, .{mock_audio});
    defer mock_audio.stopAndDestroy(audio_th);
    const neutrino_url = try gpa.print("http://127.0.0.1:{d}", .{mock_audio.port()});
    defer gpa.free(neutrino_url);

    var inspect: NoteInspectLlm = .{ .gpa = gpa, .io = io };
    defer inspect.deinit();

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir,
        .neutrino_url = neutrino_url,
        .llm_override = llm.mock.callbackClient(NoteInspectLlm, &inspect, NoteInspectLlm.complete),
        .auto_title = false,
    });
    const d_port = d.server.socket.address.getPort();
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
        d.deinit();
    }

    // 1. Ordinary Chat thread: spoken turn carries `spoken_turn_note`, written turn does NOT.
    const sid_chat = try createSession(gpa, io, d_port, "{\"cwd\":\".\",\"mode\":\"chat\"}");
    defer gpa.free(sid_chat);
    const ws_chat_path = try gpa.print("/sessions/{s}/voice", .{sid_chat});
    defer gpa.free(ws_chat_path);

    {
        var ws = try ws_test.WsTestClient.connect(io, d_port, ws_chat_path);
        defer ws.close();
        try ws.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"hands_free\":false}");
        const idle0 = try readUntilText(&ws, gpa, "\"state\":\"idle\"");
        gpa.free(idle0);

        try runOneSpokenTurn(&ws, gpa);
    }

    try std.testing.expectEqual(@as(usize, 1), inspect.reqs.items.len);
    const r_spoken = &inspect.reqs.items[0];
    // Spoken turn carries the spoken note in `note` and in the encoded prompt.
    try std.testing.expectEqualStrings(voice.voices.spoken_turn_note, r_spoken.last_user_note.?);
    try std.testing.expect(std.mem.find(u8, r_spoken.body, "Your reply will be spoken aloud") != null);
    // Note is NOT in user `content` and NOT in the position-0 system prompt.
    try std.testing.expectEqualStrings("lance la commande ls dans mon dossier personnel", r_spoken.last_user_content);
    try std.testing.expect(std.mem.find(u8, r_spoken.system_prompt, "Your reply will be spoken aloud") == null);

    // 2. Subsequent written turn in the SAME thread has NO spoken note & identical system prompt (KV prefix intact).
    const write_body = "{\"content\":\"fais-moi un tableau complet\"}";
    const write_req = try gpa.print(
        "POST /sessions/{s}/turns HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ sid_chat, write_body.len, write_body },
    );
    defer gpa.free(write_req);
    const write_raw = try ws_test.sendHttpSimple(gpa, io, d_port, write_req);
    defer gpa.free(write_raw);

    try std.testing.expectEqual(@as(usize, 2), inspect.reqs.items.len);
    const r_written = &inspect.reqs.items[1];
    try std.testing.expect(r_written.last_user_note == null);
    try std.testing.expectEqualStrings("fais-moi un tableau complet", r_written.last_user_content);
    try std.testing.expectEqualStrings(r_spoken.system_prompt, r_written.system_prompt);
    // The new written user message itself has no `[NOTE FOR MODEL` block appended.
    const written_pos = std.mem.find(u8, r_written.body, "fais-moi un tableau complet").?;
    try std.testing.expect(std.mem.find(u8, r_written.body[written_pos..], "NOTE FOR MODEL") == null);

    // 3. Session with `mode: "voice"` (like tau-assistant) MUST NOT get the note twice.
    const sid_voice = try createSession(gpa, io, d_port, "{\"cwd\":\".\",\"mode\":\"voice\"}");
    defer gpa.free(sid_voice);
    const ws_voice_path = try gpa.print("/sessions/{s}/voice", .{sid_voice});
    defer gpa.free(ws_voice_path);
    {
        var ws = try ws_test.WsTestClient.connect(io, d_port, ws_voice_path);
        defer ws.close();
        try ws.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"hands_free\":false}");
        const idle0 = try readUntilText(&ws, gpa, "\"state\":\"idle\"");
        gpa.free(idle0);

        try runOneSpokenTurn(&ws, gpa);
    }

    try std.testing.expectEqual(@as(usize, 3), inspect.reqs.items.len);
    const r_voice_mode = &inspect.reqs.items[2];
    try std.testing.expect(r_voice_mode.last_user_note == null);
    try std.testing.expect(std.mem.find(u8, r_voice_mode.body, "Your reply will be spoken aloud") == null);
}
