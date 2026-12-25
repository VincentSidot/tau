//! Deterministic HTTP/1.1 daemon tests for the encrypted-at-rest session vault (`#32`)
//! and Neutrino `/v1/cache/key` synchronization (`neutrino #160`).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");

const Daemon = daemon_mod.Daemon;
const Allocator = std.mem.Allocator;

const VaultTrackingLlm = struct {
    push_count: u32 = 0,
    delete_count: u32 = 0,
    last_key_id: [32]u8 = undefined,
    last_key_id_len: usize = 0,
    saw_kv_key_id: bool = false,
    saw_no_disk_cache: bool = false,

    fn client(self: *@This()) llm.Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeStream,
            .pushKvKeyFn = pushKvKey,
            .deleteKvKeyFn = deleteKvKey,
        };
    }

    fn completeStream(
        raw: *anyopaque,
        gpa: Allocator,
        req: llm.ChatRequest,
        _: ?llm.DeltaSink,
        _: *const std.atomic.Value(bool),
    ) llm.Error!llm.CompletionResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (req.kv_key_id != null) self.saw_kv_key_id = true;
        if (req.no_disk_cache) self.saw_no_disk_cache = true;
        return llm.mock.textResult(gpa, "ok");
    }

    fn pushKvKey(raw: *anyopaque, key_b64: []const u8, key_id: []const u8) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (key_b64.len != 44) return false;
        self.push_count += 1;
        const n = @min(key_id.len, self.last_key_id.len);
        @memcpy(self.last_key_id[0..n], key_id[0..n]);
        self.last_key_id_len = n;
        return true;
    }

    fn deleteKvKey(raw: *anyopaque, _: Allocator, _: ?[]const u8) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.delete_count += 1;
        return true;
    }
};

test "Daemon /vault/* lifecycle: 423 Locked, private bypass, slots, migrate, export & Neutrino KV sync" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    const sock = try gpa.print("/tmp/tau-vault-http-{s}.sock", .{tmp.sub_path});
    defer gpa.free(sock);
    std.Io.Dir.cwd().deleteFile(io, sock) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, sock) catch {};

    var tracker: VaultTrackingLlm = .{};
    var d = try Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock },
        .sessions_dir = dir,
        .llm_override = tracker.client(),
    });
    defer d.deinit();

    const addr = try std.Io.net.UnixAddress.init(sock);
    const th = try std.Thread.spawn(.{}, Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        th.join();
        var waited_ms: u32 = 0;
        while (d.active_workers.load(.acquire) > 0 and waited_ms < 2000) {
            io.sleep(.fromMilliseconds(5), .awake) catch break;
            waited_ms += 5;
        }
    }

    // 1. Initial status: uninitialized.
    {
        const r = try test_http.get(gpa, io, addr, "/vault/status");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
        const p = try std.json.parseFromSlice(protocol.vault.VaultStatusResponse, gpa, test_http.bodyOf(r).?, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        try std.testing.expect(!p.value.initialized);
        try std.testing.expect(!p.value.unlocked);
    }

    // 2. Create a cleartext session before vault init.
    var pre_sid: []u8 = undefined;
    {
        const body = try gpa.print("{{\"cwd\":\"{s}\"}}", .{dir});
        defer gpa.free(body);
        const r = try test_http.postJson(gpa, io, addr, "/sessions", body);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 201"));
        const p = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(r).?, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        pre_sid = try gpa.dupe(u8, p.value.id);
        try std.testing.expect(!p.value.encrypted);
    }
    defer gpa.free(pre_sid);

    // 3. Init vault with fast test Argon2id parameters -> pushes Neutrino KV key!
    {
        const r = try test_http.postJson(gpa, io, addr, "/vault/init", "{\"passphrase\":\"pw123\",\"label\":\"main\",\"argon2_t\":1,\"argon2_m\":64,\"argon2_p\":1}");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
        try std.testing.expectEqual(@as(u32, 1), tracker.push_count);
    }

    // 4. Migrate cleartext session -> migrated=1.
    {
        const r = try test_http.postJson(gpa, io, addr, "/vault/migrate", "{}");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
        const p = try std.json.parseFromSlice(protocol.vault.VaultMigrateResponse, gpa, test_http.bodyOf(r).?, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        try std.testing.expectEqual(@as(u32, 1), p.value.migrated);
    }

    // 5. Create encrypted session (default once vault is initialized) -> encrypted=true.
    var enc_sid: []u8 = undefined;
    {
        const body = try gpa.print("{{\"cwd\":\"{s}\"}}", .{dir});
        defer gpa.free(body);
        const r = try test_http.postJson(gpa, io, addr, "/sessions", body);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 201"));
        const p = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(r).?, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        enc_sid = try gpa.dupe(u8, p.value.id);
        try std.testing.expect(p.value.encrypted);
    }
    defer gpa.free(enc_sid);

    // 6. Lock vault -> calls DELETE /v1/cache/key on Neutrino.
    {
        const r = try test_http.postJson(gpa, io, addr, "/vault/lock", "{}");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
        try std.testing.expectEqual(@as(u32, 1), tracker.delete_count);
    }

    // 7. While locked: GET /sessions returns 423 Locked.
    {
        const r = try test_http.get(gpa, io, addr, "/sessions");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 423"));
    }

    // 8. While locked: POST /sessions (default encrypted) returns 423 Locked.
    {
        const body = try gpa.print("{{\"cwd\":\"{s}\"}}", .{dir});
        defer gpa.free(body);
        const r = try test_http.postJson(gpa, io, addr, "/sessions", body);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 423"));
    }

    // 9. While locked: POST /sessions {"private":true} STILL SUCCEEDS (201) and is RAM-only!
    {
        const body = try gpa.print("{{\"cwd\":\"{s}\",\"private\":true}}", .{dir});
        defer gpa.free(body);
        const r = try test_http.postJson(gpa, io, addr, "/sessions", body);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 201"));
    }

    // 10. Wrong passphrase returns 401 Unauthorized.
    {
        const r = try test_http.postJson(gpa, io, addr, "/vault/unlock", "{\"passphrase\":\"nope\"}");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 401"));
    }

    // 11. Correct passphrase unlocks (200) and re-pushes KV key.
    {
        const r = try test_http.postJson(gpa, io, addr, "/vault/unlock", "{\"passphrase\":\"pw123\"}");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
        try std.testing.expectEqual(@as(u32, 2), tracker.push_count);
    }

    // 12. Add secondary slot -> 201.
    var slot_id: []u8 = undefined;
    {
        var raw_kek: [32]u8 = @splat(0x42);
        var kek_b64: [44]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&kek_b64, &raw_kek);
        const body = try gpa.print("{{\"kind\":\"os_keyring\",\"label\":\"test-kr\",\"kek_b64\":\"{s}\"}}", .{kek_b64});
        defer gpa.free(body);
        const r = try test_http.postJson(gpa, io, addr, "/vault/slots", body);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 201"));
        const p = try std.json.parseFromSlice(protocol.vault.VaultAddSlotResponse, gpa, test_http.bodyOf(r).?, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        slot_id = try gpa.dupe(u8, p.value.slot.id);
    }
    defer gpa.free(slot_id);

    // 13. Delete secondary slot -> 200.
    {
        const path = try gpa.print("/vault/slots/{s}", .{slot_id});
        defer gpa.free(path);
        const r = try test_http.request(gpa, io, addr, "DELETE", path, null, null);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
    }

    // 14. Export single encrypted session DEK -> 200 with wrapped_dek_b64.
    {
        const body = try gpa.print("{{\"session_id\":\"{s}\",\"passphrase\":\"guest-pw\",\"argon2_t\":1,\"argon2_m\":64,\"argon2_p\":1}}", .{enc_sid});
        defer gpa.free(body);
        const r = try test_http.postJson(gpa, io, addr, "/vault/export-session", body);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
        const p = try std.json.parseFromSlice(protocol.vault.VaultExportSessionResponse, gpa, test_http.bodyOf(r).?, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        try std.testing.expectEqualStrings(enc_sid, p.value.session_id);
        try std.testing.expect(p.value.wrapped_dek_b64.len > 0);
    }
}

test "Daemon temporary share grants: live vs frozen, markdown format, revoke & lock wipe" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    const sock = try gpa.print("/tmp/tau-grants-http-{s}.sock", .{tmp.sub_path});
    defer gpa.free(sock);
    std.Io.Dir.cwd().deleteFile(io, sock) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, sock) catch {};

    var tracker: VaultTrackingLlm = .{};
    var d = try Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock },
        .sessions_dir = dir,
        .llm_override = tracker.client(),
    });
    defer d.deinit();

    const addr = try std.Io.net.UnixAddress.init(sock);
    const th = try std.Thread.spawn(.{}, Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        th.join();
        var waited_ms: u32 = 0;
        while (d.active_workers.load(.acquire) > 0 and waited_ms < 2000) {
            io.sleep(.fromMilliseconds(5), .awake) catch break;
            waited_ms += 5;
        }
    }

    // Init vault + create encrypted session with 1 user message.
    {
        const r = try test_http.postJson(gpa, io, addr, "/vault/init", "{\"passphrase\":\"pw123\",\"argon2_t\":1,\"argon2_m\":64,\"argon2_p\":1}");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
    }
    var sid: []u8 = undefined;
    {
        const body = try gpa.print("{{\"cwd\":\"{s}\"}}", .{dir});
        defer gpa.free(body);
        const r = try test_http.postJson(gpa, io, addr, "/sessions", body);
        defer gpa.free(r);
        const p = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(r).?, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        sid = try gpa.dupe(u8, p.value.id);
    }
    defer gpa.free(sid);

    const n2 = try d.engine.store.appendNode(sid, .{ .id = "", .kind = .user, .content = "initial visible message" });
    defer gpa.free(n2);

    // Create 1 frozen grant and 1 live grant.
    var frozen_tok: []u8 = undefined;
    var frozen_id: []u8 = undefined;
    {
        const body = try gpa.print("{{\"session_id\":\"{s}\",\"ttl_seconds\":600,\"frozen\":true,\"label\":\"snap\"}}", .{sid});
        defer gpa.free(body);
        const r = try test_http.postJson(gpa, io, addr, "/vault/grants", body);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 201"));
        const p = try std.json.parseFromSlice(protocol.vault.CreateGrantResponse, gpa, test_http.bodyOf(r).?, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        frozen_tok = try gpa.dupe(u8, p.value.token);
        frozen_id = try gpa.dupe(u8, p.value.grant.id);
        try std.testing.expect(p.value.grant.max_seq != null);
    }
    defer gpa.free(frozen_tok);
    defer gpa.free(frozen_id);

    var live_tok: []u8 = undefined;
    var live_id: []u8 = undefined;
    {
        const body = try gpa.print("{{\"session_id\":\"{s}\",\"ttl_seconds\":600,\"frozen\":false}}", .{sid});
        defer gpa.free(body);
        const r = try test_http.postJson(gpa, io, addr, "/vault/grants", body);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 201"));
        const p = try std.json.parseFromSlice(protocol.vault.CreateGrantResponse, gpa, test_http.bodyOf(r).?, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        live_tok = try gpa.dupe(u8, p.value.token);
        live_id = try gpa.dupe(u8, p.value.grant.id);
        try std.testing.expect(p.value.grant.max_seq == null);
    }
    defer gpa.free(live_tok);
    defer gpa.free(live_id);

    // Append a new secret message AFTER the grants were created.
    const n3 = try d.engine.store.appendNode(sid, .{ .id = "", .kind = .user, .content = "FUTURE_AFTER_FREEZE" });
    defer gpa.free(n3);

    // Frozen grant hides n3; live grant sees n3; markdown format works.
    {
        const p_frozen = try gpa.print("/share/{s}", .{frozen_tok});
        defer gpa.free(p_frozen);
        const r = try test_http.get(gpa, io, addr, p_frozen);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
        try std.testing.expect(std.mem.find(u8, r, "initial visible message") != null);
        try std.testing.expect(std.mem.find(u8, r, "FUTURE_AFTER_FREEZE") == null);
    }
    {
        const p_live = try gpa.print("/share/{s}?format=md", .{live_tok});
        defer gpa.free(p_live);
        const r = try test_http.get(gpa, io, addr, p_live);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
        try std.testing.expect(std.mem.find(u8, r, "FUTURE_AFTER_FREEZE") != null);
    }

    // Revoke frozen grant -> 401 immediately.
    {
        const p_del = try gpa.print("/vault/grants/{s}", .{frozen_id});
        defer gpa.free(p_del);
        const r = try test_http.request(gpa, io, addr, "DELETE", p_del, null, null);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
    }
    {
        const p_frozen = try gpa.print("/share/{s}", .{frozen_tok});
        defer gpa.free(p_frozen);
        const r = try test_http.get(gpa, io, addr, p_frozen);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 401"));
    }

    // Locking vault revokes remaining live grant permanently (even after unlock).
    {
        const r = try test_http.postJson(gpa, io, addr, "/vault/lock", "{}");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
    }
    {
        const r = try test_http.postJson(gpa, io, addr, "/vault/unlock", "{\"passphrase\":\"pw123\"}");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
    }
    {
        const p_live = try gpa.print("/share/{s}", .{live_tok});
        defer gpa.free(p_live);
        const r = try test_http.get(gpa, io, addr, p_live);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 401"));
    }
}

test "Daemon Agent Skills: GET /skills, session creation composition, and append-only POST /sessions/:id/skills" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(base);
    const sessions_dir = try gpa.print("{s}/sessions", .{base});
    defer gpa.free(sessions_dir);
    const cfg_dir = try gpa.print("{s}/cfg", .{base});
    defer gpa.free(cfg_dir);
    const skill_dir = try gpa.print("{s}/skills/verify-demo", .{cfg_dir});
    defer gpa.free(skill_dir);
    try std.Io.Dir.cwd().createDirPath(io, skill_dir);
    const skill_file = try gpa.print("{s}/SKILL.md", .{skill_dir});
    defer gpa.free(skill_file);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = skill_file,
        .data = "---\nname: verify-demo\ndescription: Always verify output\n---\n\nIRON_LAW_MARKER",
    });

    const sock = try gpa.print("/tmp/tau-skills-http-{s}.sock", .{tmp.sub_path});
    defer gpa.free(sock);
    std.Io.Dir.cwd().deleteFile(io, sock) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, sock) catch {};

    var tracker: VaultTrackingLlm = .{};
    var d = try Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock },
        .sessions_dir = sessions_dir,
        .global_config_dir = cfg_dir,
        .llm_override = tracker.client(),
    });
    defer d.deinit();

    const addr = try std.Io.net.UnixAddress.init(sock);
    const th = try std.Thread.spawn(.{}, Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        th.join();
        var waited_ms: u32 = 0;
        while (d.active_workers.load(.acquire) > 0 and waited_ms < 2000) {
            io.sleep(.fromMilliseconds(5), .awake) catch break;
            waited_ms += 5;
        }
    }

    // 1. GET /skills lists verify-demo.
    {
        const r = try test_http.get(gpa, io, addr, "/skills");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
        try std.testing.expect(std.mem.find(u8, r, "verify-demo") != null);
    }

    // 2. POST /sessions with skills=["verify-demo"] composes skill into position-0 system prompt.
    var sid: []u8 = undefined;
    {
        const body = try gpa.print("{{\"cwd\":\"{s}\",\"skills\":[\"verify-demo\"]}}", .{base});
        defer gpa.free(body);
        const r = try test_http.postJson(gpa, io, addr, "/sessions", body);
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 201"));
        const p = try std.json.parseFromSlice(protocol.SessionSummary, gpa, test_http.bodyOf(r).?, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        sid = try gpa.dupe(u8, p.value.id);
    }
    defer gpa.free(sid);

    {
        const path = try gpa.print("/sessions/{s}", .{sid});
        defer gpa.free(path);
        const r = try test_http.get(gpa, io, addr, path);
        defer gpa.free(r);
        try std.testing.expect(std.mem.find(u8, r, "IRON_LAW_MARKER") != null);
    }

    // 3. POST /sessions/:id/skills appends skill node without modifying position-0.
    {
        const path = try gpa.print("/sessions/{s}/skills", .{sid});
        defer gpa.free(path);
        const r = try test_http.postJson(gpa, io, addr, path, "{\"name\":\"verify-demo\"}");
        defer gpa.free(r);
        try std.testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200"));
        try std.testing.expect(std.mem.find(u8, r, "\"node_id\":\"n2\"") != null);
    }
}
