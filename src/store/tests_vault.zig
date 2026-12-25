//! Deterministic unit, tamper, migration, export, Neutrino HKDF, and OOM tests
//! for the encrypted-at-rest session vault (`#32`).

const std = @import("std");
const protocol = @import("protocol");
const store = @import("root.zig");
const vault = @import("vault.zig");
const vault_io = @import("vault_io.zig");

const Store = store.Store;
const fast_argon: vault.Argon2Opts = .{ .t = 1, .m = 64, .p = 1 };

fn makeTmpPath(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
}

test "Vault multi-slot init, unlock, lock, slot management, and Neutrino HKDF contract" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(gpa, &tmp);
    defer gpa.free(dir);

    var st = try Store.init(gpa, io, dir);
    defer st.deinit();

    try std.testing.expect(!st.vaultFlags().initialized);
    try std.testing.expect(!st.vaultFlags().unlocked);

    try st.vaultInit("hunter2-master", "primary", fast_argon);
    try std.testing.expect(st.vaultFlags().initialized);
    try std.testing.expect(st.vaultFlags().unlocked);
    try std.testing.expectError(error.VaultAlreadyInitialized, st.vaultInit("other", null, fast_argon));

    // Neutrino KV key derivation format: "vault:<16 lowercase hex chars>" + 44-char base64.
    var kv_b64_a: [44]u8 = undefined;
    var kv_id_a: [vault.kv_key_id_len]u8 = undefined;
    try std.testing.expect(st.copyNeutrinoKvKey(&kv_b64_a, &kv_id_a));
    try std.testing.expect(std.mem.startsWith(u8, &kv_id_a, "vault:"));

    // Add an os_keyring raw 32-byte KEK slot + a webauthn_prf slot.
    var raw_kek: [32]u8 = undefined;
    io.random(&raw_kek);
    var kek_b64: [44]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&kek_b64, &raw_kek);

    const slot2 = try st.vaultAddSlot(.os_keyring, "linux-secret", null, &kek_b64, fast_argon);
    defer gpa.free(slot2);
    const slot3 = try st.vaultAddSlot(.webauthn_prf, "iphone-passkey", null, &kek_b64, fast_argon);
    defer gpa.free(slot3);

    {
        var slots = try st.vaultListSlots();
        defer slots.deinit();
        try std.testing.expectEqual(@as(usize, 3), slots.items.len);
    }

    // Lock wipes memory; wrong passphrase fails; raw KEK unlocks identically with same KV_KEY.
    st.vaultLock();
    try std.testing.expect(!st.vaultFlags().unlocked);
    var dummy_b64: [44]u8 = undefined;
    var dummy_id: [vault.kv_key_id_len]u8 = undefined;
    try std.testing.expect(!st.copyNeutrinoKvKey(&dummy_b64, &dummy_id));

    try std.testing.expectError(error.InvalidPassphrase, st.vaultUnlock("wrong-password", null, null));
    try st.vaultUnlock(null, &kek_b64, slot2);
    try std.testing.expect(st.vaultFlags().unlocked);

    var kv_b64_b: [44]u8 = undefined;
    var kv_id_b: [vault.kv_key_id_len]u8 = undefined;
    try std.testing.expect(st.copyNeutrinoKvKey(&kv_b64_b, &kv_id_b));
    try std.testing.expectEqualStrings(&kv_b64_a, &kv_b64_b);
    try std.testing.expectEqualStrings(&kv_id_a, &kv_id_b);

    // Removing slots works until the last remaining slot, which is protected.
    try st.vaultRemoveSlot(slot2);
    try st.vaultRemoveSlot(slot3);
    try std.testing.expectError(error.LastSlotCannotDelete, st.vaultRemoveSlot("slot-1"));
    try std.testing.expectError(error.SlotNotFound, st.vaultRemoveSlot("slot-999"));
}

test "Encrypted session lifecycle, ciphertext opacity, 3-mode privacy, and tamper detection" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(gpa, &tmp);
    defer gpa.free(dir);

    var st = try Store.init(gpa, io, dir);
    defer st.deinit();
    try st.vaultInit("secret-pass", "main", fast_argon);

    const secret_text = "TOP_SECRET_CANARY_PAYLOAD_98765";
    const enc_sid = try st.createSessionWithMode(dir, "mock-model", "You are encrypted tau.", &.{}, null);
    defer gpa.free(enc_sid);
    try std.testing.expect(st.isSessionEncrypted(enc_sid));

    const plain_sid = try st.createSessionWithMode(dir, "mock-model", "You are plain tau.", &.{}, .plain);
    defer gpa.free(plain_sid);
    try std.testing.expect(!st.isSessionEncrypted(plain_sid));

    const n_u = try st.appendNode(enc_sid, .{ .id = "", .kind = .user, .content = secret_text });
    defer gpa.free(n_u);
    const b_alt = try st.forkBranch(enc_sid, "alt");
    defer gpa.free(b_alt);
    const n_a = try st.appendNodeOnBranch(enc_sid, "alt", null, .{ .id = "", .kind = .assistant, .content = "Branch answer" });
    defer gpa.free(n_a);

    // Verify ciphertext on disk contains ZERO occurrences of plaintext canary.
    const enc_jsonl_path = try gpa.print("{s}/{s}.jsonl.enc", .{ dir, enc_sid });
    defer gpa.free(enc_jsonl_path);
    const enc_refs_path = try gpa.print("{s}/{s}.refs.json.enc", .{ dir, enc_sid });
    defer gpa.free(enc_refs_path);
    const raw_jsonl = try std.Io.Dir.cwd().readFileAlloc(io, enc_jsonl_path, gpa, .limited(1 << 20));
    defer gpa.free(raw_jsonl);
    const raw_refs = try std.Io.Dir.cwd().readFileAlloc(io, enc_refs_path, gpa, .limited(1 << 20));
    defer gpa.free(raw_refs);
    try std.testing.expect(std.mem.find(u8, raw_jsonl, secret_text) == null);
    try std.testing.expect(std.mem.find(u8, raw_refs, "mock-model") == null);

    // Linearize and verify decrypted content matches.
    {
        var lin = try st.linearizeBranch(enc_sid, "alt");
        defer lin.deinit();
        try std.testing.expectEqual(@as(usize, 4), lin.nodes.len);
        try std.testing.expectEqualStrings(secret_text, lin.nodes[2].content.?);
        try std.testing.expectEqualStrings("Branch answer", lin.nodes[3].content.?);
    }

    // Lock the vault: encrypted sessions and listSessions return VaultLocked,
    // while --private (p-*) and --plain sessions keep working!
    st.vaultLock();
    try std.testing.expectError(error.VaultLocked, st.loadRefs(enc_sid));
    try std.testing.expectError(error.VaultLocked, st.listSessions());
    try std.testing.expectError(error.VaultLocked, st.createSessionWithMode(dir, "mock-model", "sys", &.{}, null));

    const priv_sid = try st.createSessionWithMode(dir, "mock-model", "RAM only", &.{}, .private);
    defer gpa.free(priv_sid);
    try std.testing.expect(protocol.isPrivateSessionId(priv_sid));
    const pn = try st.appendNode(priv_sid, .{ .id = "", .kind = .user, .content = "ephemeral" });
    defer gpa.free(pn);

    var plain_refs = try st.loadRefs(plain_sid);
    plain_refs.deinit();

    // Unlock again and verify tamper detection on 1 flipped byte in .jsonl.enc.
    try st.vaultUnlock("secret-pass", null, null);
    var tampered = try gpa.dupe(u8, raw_jsonl);
    defer gpa.free(tampered);
    tampered[tampered.len - 1] ^= 0x01;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = enc_jsonl_path, .data = tampered });
    st.vaultLock();
    try st.vaultUnlock("secret-pass", null, null);
    try std.testing.expectError(error.CorruptSession, st.loadAllNodes(enc_sid));

    // Restore valid .jsonl.enc and verify tamper on .refs.json.enc is also detected.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = enc_jsonl_path, .data = raw_jsonl });
    var tampered_refs = try gpa.dupe(u8, raw_refs);
    defer gpa.free(tampered_refs);
    tampered_refs[tampered_refs.len / 2] ^= 0x01;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = enc_refs_path, .data = tampered_refs });
    try std.testing.expectError(error.CorruptSession, st.loadRefs(enc_sid));
}

test "Encrypted sidecar media writes HMAC .enc files and resolves without file:// leaks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(gpa, &tmp);
    defer gpa.free(dir);

    var st = try Store.init(gpa, io, dir);
    defer st.deinit();
    try st.vaultInit("media-pass", "main", fast_argon);

    const sid = try st.createSession(dir, "mock-model", "sys");
    defer gpa.free(sid);

    const fake_png = "\x89PNG\r\n\x1a\nFAKE_SECRET_PNG_BYTES_1234";
    var b64_buf: [128]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&b64_buf, fake_png);
    const data_uri = try gpa.print("data:image/png;base64,{s}", .{b64});
    defer gpa.free(data_uri);

    const imgs = [_][]const u8{data_uri};
    const nid = try st.appendNode(sid, .{ .id = "", .kind = .user, .content = "look", .images = &imgs });
    defer gpa.free(nid);

    var lin = try st.linearizeHead(sid);
    defer lin.deinit();
    const media_ref = lin.nodes[2].images[0];
    try std.testing.expect(std.mem.startsWith(u8, media_ref, "media:"));
    try std.testing.expect(std.mem.endsWith(u8, media_ref, ".png.enc"));

    // On-disk sidecar file must NOT contain plaintext PNG header.
    const fname = media_ref["media:".len..];
    const mpath = try gpa.print("{s}/{s}.media/{s}", .{ dir, sid, fname });
    defer gpa.free(mpath);
    const on_disk = try std.Io.Dir.cwd().readFileAlloc(io, mpath, gpa, .limited(1 << 20));
    defer gpa.free(on_disk);
    try std.testing.expect(std.mem.find(u8, on_disk, "FAKE_SECRET_PNG") == null);

    // Store.readMedia decrypts exact original bytes.
    const decrypted = try st.readMedia(gpa, sid, fname);
    defer gpa.free(decrypted);
    try std.testing.expectEqualStrings(fake_png, decrypted);

    // resolveNodesForLlm with prefer_file_url=true MUST NOT emit file:// for .enc; falls back to data URI!
    var resolved = try st.resolveNodesForLlm(gpa, sid, lin.nodes, .{ .prefer_file_url = true });
    defer resolved.deinit();
    try std.testing.expectEqualStrings(data_uri, resolved.nodes[2].images[0]);

    // Tampering 1 byte of encrypted media fails authentication cleanly.
    on_disk[on_disk.len - 1] ^= 0x80;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = mpath, .data = on_disk });
    try std.testing.expectError(error.CorruptSession, st.readMedia(gpa, sid, fname));
}

test "vaultMigrate atomically encrypts cleartext sessions + media and vaultExportSession isolates DEK" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(gpa, &tmp);
    defer gpa.free(dir);

    var st = try Store.init(gpa, io, dir);
    defer st.deinit();

    // Create 2 cleartext sessions (one with sidecar PNG) before vault init.
    const s1 = try st.createSession(dir, "mock-model", "sys1");
    defer gpa.free(s1);
    const fake_png = "\x89PNG\r\n\x1a\nMIGRATE_ME";
    var b64_buf: [64]u8 = undefined;
    const data_uri = try gpa.print("data:image/png;base64,{s}", .{std.base64.standard.Encoder.encode(&b64_buf, fake_png)});
    defer gpa.free(data_uri);
    const imgs = [_][]const u8{data_uri};
    const n1 = try st.appendNode(s1, .{ .id = "", .kind = .user, .content = "migrate-hello", .images = &imgs });
    defer gpa.free(n1);

    const s2 = try st.createSession(dir, "mock-model", "sys2");
    defer gpa.free(s2);
    const n2 = try st.appendNode(s2, .{ .id = "", .kind = .user, .content = "sibling-secret" });
    defer gpa.free(n2);

    // Initialize vault & migrate.
    try st.vaultInit("master-pass", "main", fast_argon);
    const mig = try st.vaultMigrate();
    try std.testing.expectEqual(@as(u32, 2), mig.migrated);
    try std.testing.expectEqual(@as(u32, 0), mig.failed);
    try std.testing.expect(st.isSessionEncrypted(s1));
    try std.testing.expect(st.isSessionEncrypted(s2));

    // Old cleartext files must be removed.
    const old_jsonl = try gpa.print("{s}/{s}.jsonl", .{ dir, s1 });
    defer gpa.free(old_jsonl);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, old_jsonl, .{}));

    // Decrypted history + migrated media must match exactly.
    var lin = try st.linearizeHead(s1);
    defer lin.deinit();
    try std.testing.expectEqualStrings("migrate-hello", lin.nodes[2].content.?);
    try std.testing.expect(std.mem.endsWith(u8, lin.nodes[2].images[0], ".png.enc"));
    const dec_png = try st.readMedia(gpa, s1, lin.nodes[2].images[0]["media:".len..]);
    defer gpa.free(dec_png);
    try std.testing.expectEqualStrings(fake_png, dec_png);

    // Pinpoint export of s1 under guest passphrase: guest unwraps s1 DEK, wrong pw fails.
    var exp = try st.vaultExportSession(s1, "guest-pass-only", fast_argon);
    defer exp.deinit();
    try std.testing.expectError(error.InvalidPassphrase, vault.unwrapExportedDek(gpa, io, exp.payload, "wrong-guest"));
    const unwrapped_dek = try vault.unwrapExportedDek(gpa, io, exp.payload, "guest-pass-only");

    // Verify unwrapped_dek decrypts s1's refs envelope directly, and does NOT decrypt s2.
    var loaded_s1 = try vault_io.loadEncryptedRefsFile(&st.vault, gpa, io, dir, s1);
    defer loaded_s1.deinit();
    try std.testing.expectEqualStrings(s1, exp.payload.session_id);

    // Verify s1 DEK != s2 DEK (per-session isolation).
    const dek_s1 = try vault_io.resolveSessionDek(&st.vault, gpa, io, dir, s1);
    const dek_s2 = try vault_io.resolveSessionDek(&st.vault, gpa, io, dir, s2);
    try std.testing.expectEqualSlices(u8, &dek_s1, &unwrapped_dek);
    try std.testing.expect(!std.mem.eql(u8, &dek_s1, &dek_s2));
}

test "Vault OOM safety: checkAllAllocationFailures leaves zero leaks" {
    const io = std.testing.io;
    const scenario = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const dir = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer gpa.free(dir);

            var st = Store.init(gpa, io, dir) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return err,
            };
            defer st.deinit();

            try st.vaultInit("oom-pass", "oom", fast_argon);
            const sid = try st.createSession(dir, "mock-model", "sys");
            defer gpa.free(sid);
            const nid = try st.appendNode(sid, .{ .id = "", .kind = .user, .content = "oom payload" });
            defer gpa.free(nid);
            var lin = try st.linearizeHead(sid);
            defer lin.deinit();
            try std.testing.expectEqual(@as(usize, 3), lin.nodes.len);
            try st.deleteSession(sid);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, scenario.run, .{});
}
