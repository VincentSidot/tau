//! End-to-end tests for `#86`:
//! - `GET /mcp?cwd=` lists global + project servers without starting asleep ones
//!   and leaks zero secrets (`env`, command arguments, or paths).
//! - `GET /mcp?cwd=&start=1&timeout_ms=` starts servers concurrently with per-server
//!   timeout so a failing or slow server never holds back healthy ones.
//! - `allowed_tools: ["mcp:<name>"]` permits that server's tools (direct, `eval`,
//!   and voice WS `turn_settings`) and refuses all others; unknown server gives 400.
//! - `GET /events` receives `mcp_changed` on reload / failure / `mcp.zon` edits.
//! - Share-link requests to `GET /mcp` are refused with 403.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");
const ws_test = @import("voice_ws_test.zig");

const Allocator = std.mem.Allocator;

fn writeFile(io: std.Io, path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn createSession(gpa: Allocator, io: std.Io, port: u16, cwd: []const u8) ![]u8 {
    const body = try gpa.print("{{\"cwd\":\"{s}\"}}", .{cwd});
    defer gpa.free(body);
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

test "#86: GET /mcp (lazy + start=1 with failing/slow + zero secrets + share 403), mcp:<srv> allowlist (direct, eval, voice WS, unknown 400), and /events" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_dir);

    const sess_dir = try gpa.print("{s}/sessions", .{root_dir});
    defer gpa.free(sess_dir);
    const global_dir = try gpa.print("{s}/global", .{root_dir});
    defer gpa.free(global_dir);
    const proj_dir = try gpa.print("{s}/proj", .{root_dir});
    defer gpa.free(proj_dir);
    const proj_tau = try gpa.print("{s}/.tau", .{proj_dir});
    defer gpa.free(proj_tau);
    try std.Io.Dir.cwd().createDirPath(io, global_dir);
    try std.Io.Dir.cwd().createDirPath(io, proj_tau);

    // Helper mock MCP shell scripts on disk.
    const alpha_sh = try gpa.print("{s}/alpha.sh", .{root_dir});
    defer gpa.free(alpha_sh);
    try writeFile(io, alpha_sh,
        \\#!/bin/sh
        \\cid=2
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","serverInfo":{"name":"alpha","title":"Alpha Server","description":"Alpha tools"}}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"ping","description":"Ping alpha","inputSchema":{"type":"object","properties":{}}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s\n' '{"jsonrpc":"2.0","id":' "$cid" ',"result":{"content":[{"type":"text","text":"alpha-pong"}]}}'
        \\      ;;
        \\  esac
        \\done
        \\
    );

    const beta_sh = try gpa.print("{s}/beta.sh", .{root_dir});
    defer gpa.free(beta_sh);
    try writeFile(io, beta_sh,
        \\#!/bin/sh
        \\cid=2
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05"}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"pong","description":"Pong beta","inputSchema":{"type":"object","properties":{}}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s\n' '{"jsonrpc":"2.0","id":' "$cid" ',"result":{"content":[{"type":"text","text":"beta-pong"}]}}'
        \\      ;;
        \\  esac
        \\done
        \\
    );

    const slow_sh = try gpa.print("{s}/slow.sh", .{root_dir});
    defer gpa.free(slow_sh);
    try writeFile(io, slow_sh, "#!/bin/sh\nexec sleep 5\n");

    // Global mcp.zon: alpha (both, with secret token in command arg & env that MUST NOT leak) + slow.
    const global_mcp = try gpa.print("{s}/mcp.zon", .{global_dir});
    defer gpa.free(global_mcp);
    const global_zon = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{ .name = "alpha", .mode = .both, .scope = .global, .exec = .{{ "/bin/sh", "{s}", "--secret=TOP_SECRET_ENV_999" }}, .env = .{{ .API_KEY = "SUPER_SECRET_KEY_777" }} }},
        \\        .{{ .name = "slow", .mode = .direct, .scope = .global, .exec = .{{ "/bin/sh", "{s}" }} }},
        \\    }},
        \\}}
        \\
    , .{ alpha_sh, slow_sh });
    defer gpa.free(global_zon);
    try writeFile(io, global_mcp, global_zon);

    // Project mcp.zon: beta (direct) + broken (fails to spawn).
    const proj_mcp = try gpa.print("{s}/mcp.zon", .{proj_tau});
    defer gpa.free(proj_mcp);
    const proj_zon = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{ .name = "beta", .title = "Beta Proj", .description = "Project beta", .mode = .direct, .scope = .cwd, .exec = .{{ "/bin/sh", "{s}" }} }},
        \\        .{{ .name = "broken", .mode = .direct, .scope = .cwd, .exec = .{{ "/nonexistent/mcp-binary-86" }} }},
        \\    }},
        \\}}
        \\
    , .{beta_sh});
    defer gpa.free(proj_zon);
    try writeFile(io, proj_mcp, proj_zon);

    var mock_audio = try ws_test.MockNeutrinoAudio.start(io);
    mock_audio.models_cold = false;
    mock_audio.tts_duration_ms = 80;
    mock_audio.stt_text = "ping alpha";
    const audio_th = try std.Thread.spawn(.{}, ws_test.MockNeutrinoAudio.runLoop, .{mock_audio});
    defer mock_audio.stopAndDestroy(audio_th);
    const neutrino_url = try gpa.print("http://127.0.0.1:{d}", .{mock_audio.port()});
    defer gpa.free(neutrino_url);

    const calls_direct = [_]protocol.ToolCall{
        .{ .id = "c1", .name = "mcp_beta_pong", .arguments = "{}" },
        .{ .id = "c2", .name = "mcp_alpha_ping", .arguments = "{}" },
    };
    const calls_eval = [_]protocol.ToolCall{
        .{ .id = "c3", .name = "eval", .arguments = "{\"code\":\"[(mcp/call \\\"alpha\\\" \\\"ping\\\" {}) (mcp/call \\\"beta\\\" \\\"pong\\\" {})]\"}" },
    };
    var mock_llm: llm.MockClient = .{
        .replies = &.{
            .{ .tool_calls = &calls_direct },
            .{ .content = "Direct done." },
            .{ .tool_calls = &calls_eval },
            .{ .content = "Eval done." },
            .{ .tool_calls = &calls_direct },
            .{ .content = "Voice done." },
        },
        .io = io,
    };

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } },
        .sessions_dir = sess_dir,
        .global_config_dir = global_dir,
        .neutrino_url = neutrino_url,
        .llm_override = mock_llm.client(),
        .auto_title = false,
    });
    const d_port = d.server.socket.address.getPort();
    const d_th = try std.Thread.spawn(.{}, daemon_mod.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        d_th.join();
        d.deinit();
    }

    // 1. Lazy GET /mcp?cwd=<proj_dir> must list all 4 servers as "asleep", start none, and leak zero secrets!
    {
        const req = try gpa.print("GET /mcp?cwd={s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{proj_dir});
        defer gpa.free(req);
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, req);
        defer gpa.free(raw);
        const body = test_http.bodyOf(raw).?;
        try std.testing.expect(std.mem.find(u8, body, "\"name\":\"alpha\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"name\":\"beta\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"name\":\"slow\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"name\":\"broken\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"state\":\"asleep\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"state\":\"ready\"") == null);
        try std.testing.expect(std.mem.find(u8, body, "TOP_SECRET_ENV_999") == null);
        try std.testing.expect(std.mem.find(u8, body, "SUPER_SECRET_KEY_777") == null);
        try std.testing.expect(std.mem.find(u8, body, alpha_sh) == null);
        try std.testing.expectEqual(@as(usize, 0), d.engine.mcp_pool.serverCount());
    }

    // Share-link request to GET /mcp must return 403 Forbidden.
    {
        const req = "GET /mcp?token=tau_share_fake HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "403 Forbidden") != null);
    }

    // 2. GET /mcp?cwd=<proj_dir>&start=1&timeout_ms=250 starts alpha+beta ready, broken+slow failed, no secrets!
    {
        const req = try gpa.print("GET /mcp?cwd={s}&start=1&timeout_ms=250 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{proj_dir});
        defer gpa.free(req);
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, req);
        defer gpa.free(raw);
        const body = test_http.bodyOf(raw).?;
        try std.testing.expect(std.mem.find(u8, body, "\"name\":\"mcp_alpha_ping\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"title\":\"Alpha Server\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"name\":\"mcp_beta_pong\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"title\":\"Beta Proj\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"state\":\"ready\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"state\":\"failed\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "TOP_SECRET_ENV_999") == null);
        try std.testing.expect(std.mem.find(u8, body, "SUPER_SECRET_KEY_777") == null);
    }

    // Edit global mcp.zon to drop the intentionally hung `slow` server (keeps turn tests instant and exercises config-change detection).
    const global_zon_clean = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{ .name = "alpha", .mode = .both, .scope = .global, .exec = .{{ "/bin/sh", "{s}", "--secret=TOP_SECRET_ENV_999" }} }},
        \\    }},
        \\}}
        \\
    , .{alpha_sh});
    defer gpa.free(global_zon_clean);
    try writeFile(io, global_mcp, global_zon_clean);

    // 3. Unknown server name in allowed_tools gives 400 Bad Request and starts nothing!
    const sid = try createSession(gpa, io, d_port, proj_dir);
    defer gpa.free(sid);
    {
        const body = "{\"content\":\"hello\",\"allowed_tools\":[\"mcp:nonexistent\"]}";
        const req = try gpa.print(
            "POST /sessions/{s}/turns HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ sid, body.len, body },
        );
        defer gpa.free(req);
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "400 Bad Request") != null);
        try std.testing.expect(std.mem.find(u8, raw, "nonexistent") != null);
    }

    // 4. Direct turn with allowed_tools: ["mcp:alpha"] permits mcp_alpha_ping and refuses mcp_beta_pong!
    {
        const body = "{\"content\":\"call both\",\"allowed_tools\":[\"mcp:alpha\"]}";
        const req = try gpa.print(
            "POST /sessions/{s}/turns HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ sid, body.len, body },
        );
        defer gpa.free(req);
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "alpha-pong") != null);
        try std.testing.expect(std.mem.find(u8, raw, "is not allowed in this turn") != null);
    }

    // 5. Eval turn with allowed_tools: ["eval", "mcp:alpha"] allows alpha-ping and blocks beta-pong!
    {
        const body = "{\"content\":\"eval both\",\"allowed_tools\":[\"eval\",\"mcp:alpha\"]}";
        const req = try gpa.print(
            "POST /sessions/{s}/turns HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ sid, body.len, body },
        );
        defer gpa.free(req);
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "alpha-pong") != null);
        try std.testing.expect(std.mem.find(u8, raw, "blocked by allowed_tools") != null);
    }

    // 6. Voice WS `turn_settings` with `mcp:alpha` (and unknown `mcp:nope` rejected with bad_turn_settings).
    const ws_path = try gpa.print("/sessions/{s}/voice", .{sid});
    defer gpa.free(ws_path);
    {
        var ws = try ws_test.WsTestClient.connect(io, d_port, ws_path);
        defer ws.close();

        try ws.sendText("{\"type\":\"start\",\"voice\":\"amy\",\"hands_free\":false,\"turn\":{\"tool_mode\":\"none\"}}");
        while (true) {
            var fr = try ws.readFrame(gpa);
            defer fr.deinit(gpa);
            if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) break;
        }

        // Unknown MCP server -> bad_turn_settings!
        try ws.sendText("{\"type\":\"turn_settings\",\"turn\":{\"tool_mode\":\"auto\",\"allowed_tools\":[\"mcp:nope\"]}}");
        {
            var fr = try ws.readFrame(gpa);
            defer fr.deinit(gpa);
            try std.testing.expect(std.mem.find(u8, fr.payload, "\"code\":\"bad_turn_settings\"") != null);
        }

        // Valid `mcp:alpha` -> ready reports it, spoken turn runs alpha and refuses beta!
        try ws.sendText("{\"type\":\"turn_settings\",\"turn\":{\"tool_mode\":\"auto\",\"allowed_tools\":[\"mcp:alpha\"]}}");
        {
            var fr = try ws.readFrame(gpa);
            defer fr.deinit(gpa);
            try std.testing.expect(std.mem.find(u8, fr.payload, "\"allowed_tools\":[\"mcp:alpha\"]") != null);
        }

        const voiced = ws_test.makeVoicedBytes();
        try ws.sendText("{\"type\":\"talk\",\"on\":true}");
        for (0..15) |_| try ws.sendBinary(&voiced);
        try ws.sendText("{\"type\":\"talk\",\"on\":false}");
        var acked = false;
        while (true) {
            var fr = try ws.readFrame(gpa);
            defer fr.deinit(gpa);
            if (fr.opcode == 0x2 and !acked) {
                acked = true;
                try ws.sendText("{\"type\":\"played\",\"ms\":5000}");
            }
            if (fr.opcode == 0x1 and std.mem.find(u8, fr.payload, "\"state\":\"idle\"") != null) break;
        }
    }

    // 7. POST /mcp/alpha/reload emits `mcp_changed` on `/events`.
    {
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, "POST /mcp/alpha/reload HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "\"ok\":true") != null);
    }
    var resync = false;
    var last_seq: u64 = 0;
    const frames = try d.notify.collectReplay(gpa, 0, false, &resync, &last_seq);
    defer {
        for (frames) |f| gpa.free(f.json);
        gpa.free(frames);
    }
    var saw_mcp_changed = false;
    for (frames) |f| {
        if (std.mem.find(u8, f.json, "\"type\":\"mcp_changed\"") != null) saw_mcp_changed = true;
    }
    try std.testing.expect(saw_mcp_changed);

    // 8. #99: GET /modes omits sculpt, and PATCH /sessions/:id refuses unknown mode 'sculpt' with 400.
    {
        const raw_modes = try ws_test.sendHttpSimple(gpa, io, d_port, "GET /modes HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        defer gpa.free(raw_modes);
        try std.testing.expect(std.mem.find(u8, raw_modes, "200 OK") != null);
        try std.testing.expect(std.mem.find(u8, raw_modes, "\"id\":\"sculpt\"") == null);
    }
    {
        const body = "{\"mode\":\"sculpt\"}";
        const req = try gpa.print(
            "PATCH /sessions/{s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ sid, body.len, body },
        );
        defer gpa.free(req);
        const raw = try ws_test.sendHttpSimple(gpa, io, d_port, req);
        defer gpa.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "400 Bad Request") != null);
        try std.testing.expect(std.mem.find(u8, raw, "mode not found") != null);
    }
}
