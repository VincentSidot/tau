//! Encrypted-at-rest session vault (`#32`): pure-Zig `std.crypto` multi-slot Master Key
//! (`Aegis256` + `Argon2id` + `HKDF-SHA256` + `HMAC-SHA256`), per-session envelope `DEK_session`,
//! and deterministic Neutrino L3 KV key derivation (`neutrino #160`).
//!
//! Zero external dependencies; all in-memory key material is explicitly wiped with
//! `std.crypto.secureZero` on `lock()` and `deinit()`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("root.zig");

const Allocator = std.mem.Allocator;
const aegis = std.crypto.aead.aegis.Aegis256;
const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const argon2 = std.crypto.pwhash.argon2;

/// Key length in bytes for Master Key (`MK`), KEKs, `DEK_session`, and Neutrino `KV_KEY`.
pub const key_len: usize = aegis.key_length;
/// Nonce length in bytes for `Aegis256` (32 bytes).
pub const nonce_len: usize = aegis.nonce_length;
/// Authentication tag length in bytes for `Aegis256` (16 bytes).
pub const tag_len: usize = aegis.tag_length;
/// Salt length in bytes for `Argon2id` passphrase slots.
pub const salt_len: usize = 16;
/// Fixed ASCII length of `"vault:" ++ hex(SHA256(KV_KEY)[0..8])`.
pub const kv_key_id_len: usize = 6 + 16;

/// Production OWASP-aligned interactive `Argon2id` parameters (64 MiB, 3 iterations, 1 lane).
pub const default_argon2_t: u32 = 3;
/// Production `Argon2id` memory cost in KiB (64 MiB).
pub const default_argon2_m: u32 = 65_536;
/// Production `Argon2id` parallelism.
pub const default_argon2_p: u24 = 1;

/// Salt constant shared with `neutrino #160` for L3 KV key derivation.
pub const neutrino_kv_salt: []const u8 = "neutrino-l3-kv-v1";
/// Info constant for vault-scoped Neutrino L3 KV key derivation.
pub const neutrino_kv_info_vault: []const u8 = "vault";

/// `Argon2id` cost tuning parameters (overridable for fast unit tests).
pub const Argon2Opts = struct {
    t: u32 = default_argon2_t,
    m: u32 = default_argon2_m,
    p: u24 = default_argon2_p,

    /// Converts to `std.crypto.pwhash.argon2.Params`.
    pub fn toParams(self: Argon2Opts) argon2.Params {
        return .{ .t = self.t, .m = self.m, .p = self.p };
    }
};

/// Serialized key slot inside `<dir_path>/vault.json`.
pub const KeySlot = struct {
    id: []const u8,
    kind: []const u8,
    label: []const u8 = "",
    created_ts: i64 = 0,
    salt_b64: ?[]const u8 = null,
    argon2_t: ?u32 = null,
    argon2_m: ?u32 = null,
    argon2_p: ?u24 = null,
    nonce_b64: []const u8,
    wrapped_mk_b64: []const u8,
    tag_b64: []const u8,
};

/// On-disk JSON document persisted atomically at `<dir_path>/vault.json`.
pub const VaultFile = struct {
    v: u32 = 1,
    next_slot: u32 = 2,
    slots: []const KeySlot,
};

/// Arena-owned parsed `VaultFile`.
pub const OwnedVaultFile = struct {
    arena: std.heap.ArenaAllocator,
    doc: VaultFile,

    /// Frees all parsed slot strings.
    pub fn deinit(self: *OwnedVaultFile) void {
        self.arena.deinit();
    }
};

/// Arena-owned list of public `VaultSlotInfo` entries for `GET /vault/status`.
pub const OwnedSlotInfos = struct {
    arena: std.heap.ArenaAllocator,
    items: []protocol.vault.VaultSlotInfo,

    /// Frees slot strings.
    pub fn deinit(self: *OwnedSlotInfos) void {
        self.arena.deinit();
    }
};

/// Exported pinpoint single-session DEK envelope (caller owns all allocated strings).
pub const OwnedSessionExport = struct {
    arena: std.heap.ArenaAllocator,
    payload: protocol.vault.VaultExportSessionResponse,

    /// Releases exported strings.
    pub fn deinit(self: *OwnedSessionExport) void {
        self.arena.deinit();
    }
};

/// In-memory vault state attached to `store.Store` (protected by `Store.mu`).
pub const Vault = struct {
    initialized: bool = false,
    unlocked: bool = false,
    master_key: [key_len]u8 = @splat(0),
    kv_key: [key_len]u8 = @splat(0),
    kv_key_id: [kv_key_id_len]u8 = @splat(0),
    dek_cache: std.StringHashMapUnmanaged([key_len]u8) = .empty,

    /// Detects whether `<dir_path>/vault.json` already exists (leaves vault locked at boot).
    pub fn probe(gpa: Allocator, io: std.Io, dir_path: []const u8) store.Error!Vault {
        const vpath = vaultPath(gpa, dir_path) catch return error.OutOfMemory;
        defer gpa.free(vpath);
        const exists = if (std.Io.Dir.cwd().openFile(io, vpath, .{ .mode = .read_only })) |f| blk: {
            f.close(io);
            break :blk true;
        } else |err| switch (err) {
            error.FileNotFound => false,
            else => return error.IoFailed,
        };
        return .{ .initialized = exists };
    }

    /// Securely wipes all key material (`MK`, `KV_KEY`, and cached `DEK_session`s) and frees cache memory.
    pub fn deinit(self: *Vault, gpa: Allocator) void {
        self.lock(gpa);
        self.dek_cache.deinit(gpa);
    }

    /// Locks the vault and wipes `MK`, `KV_KEY`, and every cached `DEK_session` with `std.crypto.secureZero`.
    pub fn lock(self: *Vault, gpa: Allocator) void {
        self.unlocked = false;
        std.crypto.secureZero(u8, &self.master_key);
        std.crypto.secureZero(u8, &self.kv_key);
        std.crypto.secureZero(u8, &self.kv_key_id);
        var it = self.dek_cache.iterator();
        while (it.next()) |kv| {
            std.crypto.secureZero(u8, kv.value_ptr);
            gpa.free(kv.key_ptr.*);
        }
        self.dek_cache.clearRetainingCapacity();
    }

    /// Returns the active Neutrino vault `kv_key_id` slice if unlocked, else `null`.
    pub fn activeKvKeyId(self: *const Vault) ?[]const u8 {
        if (!self.unlocked) return null;
        return &self.kv_key_id;
    }

    /// Copies the base64-encoded 32-byte Neutrino `KV_KEY` (44 ASCII bytes) into `out` if unlocked.
    pub fn encodeKvKeyB64(self: *const Vault, out: *[44]u8) ?[]const u8 {
        if (!self.unlocked) return null;
        return std.base64.standard.Encoder.encode(out, &self.kv_key);
    }

    /// Caches an unwrapped per-session `DEK_session` in RAM while the vault is unlocked.
    pub fn cacheDek(self: *Vault, gpa: Allocator, sid: []const u8, dek: [key_len]u8) store.Error!void {
        if (!self.unlocked) return;
        if (self.dek_cache.getPtr(sid)) |existing| {
            existing.* = dek;
            return;
        }
        const k = gpa.dupe(u8, sid) catch return error.OutOfMemory;
        errdefer gpa.free(k);
        self.dek_cache.put(gpa, k, dek) catch return error.OutOfMemory;
    }

    /// Removes and zeroizes any cached `DEK_session` for `sid`.
    pub fn evictDek(self: *Vault, gpa: Allocator, sid: []const u8) void {
        if (self.dek_cache.fetchRemove(sid)) |removed| {
            var dead = removed.value;
            std.crypto.secureZero(u8, &dead);
            gpa.free(removed.key);
        }
    }

    /// Initializes a brand-new vault with a random 256-bit `MK` and one `passphrase` slot,
    /// leaving the vault unlocked in memory.
    pub fn initNew(
        self: *Vault,
        gpa: Allocator,
        io: std.Io,
        dir_path: []const u8,
        passphrase: []const u8,
        label_opt: ?[]const u8,
        opts: Argon2Opts,
    ) store.Error!void {
        if (self.initialized) return error.VaultAlreadyInitialized;
        if (passphrase.len == 0) return error.InvalidPassphrase;

        var mk: [key_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &mk);
        io.random(&mk);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).toNanoseconds(), std.time.ns_per_s));
        const slot = try makePassphraseSlot(a, gpa, io, "slot-1", label_opt orelse "primary", now_s, passphrase, opts, mk);
        const slots = [_]KeySlot{slot};

        try writeVaultFileAtomic(gpa, io, dir_path, .{
            .v = 1,
            .next_slot = 2,
            .slots = &slots,
        });
        self.installMasterKey(mk);
        self.initialized = true;
    }

    /// Unlocks an initialized vault using either `passphrase` or a raw 32-byte `kek_b64`
    /// (for `os_keyring` / `webauthn_prf` slots), optionally targeting `slot_id_opt`.
    pub fn unlock(
        self: *Vault,
        gpa: Allocator,
        io: std.Io,
        dir_path: []const u8,
        passphrase_opt: ?[]const u8,
        kek_b64_opt: ?[]const u8,
        slot_id_opt: ?[]const u8,
    ) store.Error!void {
        if (!self.initialized) return error.VaultNotInitialized;
        var owned = try loadVaultFile(gpa, io, dir_path);
        defer owned.deinit();

        var provided_kek: [key_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &provided_kek);
        const has_raw_kek = if (kek_b64_opt) |b64| blk: {
            decodeFixedB64(key_len, b64, &provided_kek) catch return error.InvalidPassphrase;
            break :blk true;
        } else false;

        if (!has_raw_kek and (passphrase_opt == null or passphrase_opt.?.len == 0)) {
            return error.InvalidPassphrase;
        }

        for (owned.doc.slots) |slot| {
            if (slot_id_opt) |want| {
                if (!std.mem.eql(u8, slot.id, want)) continue;
            }
            var kek: [key_len]u8 = undefined;
            defer std.crypto.secureZero(u8, &kek);

            const kind = protocol.vault.SlotKind.parse(slot.kind) orelse continue;
            switch (kind) {
                .passphrase => {
                    const pw = passphrase_opt orelse continue;
                    const salt_b64 = slot.salt_b64 orelse continue;
                    var salt: [salt_len]u8 = undefined;
                    decodeFixedB64(salt_len, salt_b64, &salt) catch continue;
                    const params: argon2.Params = .{
                        .t = slot.argon2_t orelse default_argon2_t,
                        .m = slot.argon2_m orelse default_argon2_m,
                        .p = slot.argon2_p orelse default_argon2_p,
                    };
                    argon2.kdf(gpa, &kek, pw, &salt, params, .argon2id, io) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.CorruptSession,
                    };
                },
                .os_keyring, .webauthn_prf => {
                    if (!has_raw_kek) continue;
                    kek = provided_kek;
                },
            }

            if (tryUnwrapMasterKey(slot, kek)) |mk_val| {
                var mk = mk_val;
                defer std.crypto.secureZero(u8, &mk);
                self.lock(gpa);
                self.installMasterKey(mk);
                self.initialized = true;
                return;
            }
        }
        return error.InvalidPassphrase;
    }

    /// Adds a new independent key slot wrapping the currently unlocked `MK`.
    pub fn addSlot(
        self: *Vault,
        gpa: Allocator,
        io: std.Io,
        dir_path: []const u8,
        kind: protocol.vault.SlotKind,
        label_opt: ?[]const u8,
        passphrase_opt: ?[]const u8,
        kek_b64_opt: ?[]const u8,
        opts: Argon2Opts,
    ) store.Error![]u8 {
        if (!self.initialized) return error.VaultNotInitialized;
        if (!self.unlocked) return error.VaultLocked;

        var owned = try loadVaultFile(gpa, io, dir_path);
        defer owned.deinit();

        const a = owned.arena.allocator();
        const slot_id = a.print("slot-{d}", .{owned.doc.next_slot}) catch return error.OutOfMemory;
        const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).toNanoseconds(), std.time.ns_per_s));

        const new_slot: KeySlot = switch (kind) {
            .passphrase => blk: {
                const pw = passphrase_opt orelse return error.InvalidPassphrase;
                if (pw.len == 0) return error.InvalidPassphrase;
                break :blk try makePassphraseSlot(a, gpa, io, slot_id, label_opt orelse "passphrase", now_s, pw, opts, self.master_key);
            },
            .os_keyring, .webauthn_prf => blk: {
                const b64 = kek_b64_opt orelse return error.InvalidPassphrase;
                var kek: [key_len]u8 = undefined;
                defer std.crypto.secureZero(u8, &kek);
                decodeFixedB64(key_len, b64, &kek) catch return error.InvalidPassphrase;
                break :blk try makeRawKekSlot(a, io, slot_id, kind, label_opt orelse kind.label(), now_s, kek, self.master_key);
            },
        };

        const next_slots = a.alloc(KeySlot, owned.doc.slots.len + 1) catch return error.OutOfMemory;
        @memcpy(next_slots[0..owned.doc.slots.len], owned.doc.slots);
        next_slots[owned.doc.slots.len] = new_slot;

        try writeVaultFileAtomic(gpa, io, dir_path, .{
            .v = owned.doc.v,
            .next_slot = owned.doc.next_slot + 1,
            .slots = next_slots,
        });
        return gpa.dupe(u8, slot_id) catch return error.OutOfMemory;
    }

    /// Removes a key slot by `slot_id` (refuses to remove the last remaining slot).
    pub fn removeSlot(self: *Vault, gpa: Allocator, io: std.Io, dir_path: []const u8, slot_id: []const u8) store.Error!void {
        if (!self.initialized) return error.VaultNotInitialized;
        if (!self.unlocked) return error.VaultLocked;

        var owned = try loadVaultFile(gpa, io, dir_path);
        defer owned.deinit();

        var found_idx: ?usize = null;
        for (owned.doc.slots, 0..) |s, i| {
            if (std.mem.eql(u8, s.id, slot_id)) {
                found_idx = i;
                break;
            }
        }
        const idx = found_idx orelse return error.SlotNotFound;
        if (owned.doc.slots.len <= 1) return error.LastSlotCannotDelete;

        const a = owned.arena.allocator();
        const next_slots = a.alloc(KeySlot, owned.doc.slots.len - 1) catch return error.OutOfMemory;
        var out_i: usize = 0;
        for (owned.doc.slots, 0..) |s, i| {
            if (i == idx) continue;
            next_slots[out_i] = s;
            out_i += 1;
        }
        try writeVaultFileAtomic(gpa, io, dir_path, .{
            .v = owned.doc.v,
            .next_slot = owned.doc.next_slot,
            .slots = next_slots,
        });
    }

    /// Lists public metadata for all configured key slots (works even while locked).
    pub fn listSlots(self: *const Vault, gpa: Allocator, io: std.Io, dir_path: []const u8) store.Error!OwnedSlotInfos {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        if (!self.initialized) {
            return .{ .arena = arena, .items = &.{} };
        }
        var owned = try loadVaultFile(gpa, io, dir_path);
        defer owned.deinit();

        const a = arena.allocator();
        const items = a.alloc(protocol.vault.VaultSlotInfo, owned.doc.slots.len) catch return error.OutOfMemory;
        for (owned.doc.slots, 0..) |s, i| {
            items[i] = .{
                .id = a.dupe(u8, s.id) catch return error.OutOfMemory,
                .kind = a.dupe(u8, s.kind) catch return error.OutOfMemory,
                .label = a.dupe(u8, s.label) catch return error.OutOfMemory,
                .created_ts = s.created_ts,
            };
        }
        return .{ .arena = arena, .items = items };
    }

    fn installMasterKey(self: *Vault, mk: [key_len]u8) void {
        self.master_key = mk;
        deriveNeutrinoVaultKey(mk, &self.kv_key, &self.kv_key_id);
        self.unlocked = true;
    }
};

/// Derives the 32-byte Neutrino L3 KV key and its 22-byte `"vault:<hex8>"` identifier
/// using the exact contract shared with `neutrino #160`.
pub fn deriveNeutrinoVaultKey(mk: [key_len]u8, out_key: *[key_len]u8, out_id: *[kv_key_id_len]u8) void {
    const prk = HkdfSha256.extract(neutrino_kv_salt, &mk);
    HkdfSha256.expand(out_key, neutrino_kv_info_vault, prk);
    var digest: [32]u8 = undefined;
    Sha256.hash(out_key, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
    @memcpy(out_id[0..6], "vault:");
    @memcpy(out_id[6..22], &hex);
}

/// Derives a standalone per-session Neutrino L3 KV key and `"sess:<hex8>"` identifier (`tau #32` / `neutrino #160`).
pub fn deriveNeutrinoSessionKey(dek: [key_len]u8, sid: []const u8, out_key: *[key_len]u8, out_id: *[21]u8) void {
    const prk = HkdfSha256.extract(neutrino_kv_salt, &dek);
    HkdfSha256.expand(out_key, sid, prk);
    var digest: [32]u8 = undefined;
    Sha256.hash(out_key, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
    @memcpy(out_id[0..5], "sess:");
    @memcpy(out_id[5..21], &hex);
}

/// Computes an encrypted sidecar media filename `<hmac-sha256-hex>.<ext>.enc` scoped to `DEK_session`.
pub fn encryptedMediaFilename(a: Allocator, dek: [key_len]u8, raw_bytes: []const u8, ext: []const u8) Allocator.Error![]u8 {
    var mac: [32]u8 = undefined;
    HmacSha256.create(&mac, raw_bytes, &dek);
    const hex = std.fmt.bytesToHex(mac, .lower);
    return a.print("{s}.{s}.enc", .{ hex, ext });
}

/// Encrypts `plaintext` with `Aegis256`, returning `[nonce || tag || ciphertext]` (caller frees).
pub fn sealBlob(
    gpa: Allocator,
    io: std.Io,
    key: [key_len]u8,
    aad: []const u8,
    plaintext: []const u8,
) Allocator.Error![]u8 {
    const total = nonce_len + tag_len + plaintext.len;
    const out = try gpa.alloc(u8, total);
    var nonce: [nonce_len]u8 = undefined;
    io.random(&nonce);
    @memcpy(out[0..nonce_len], &nonce);
    var tag: [tag_len]u8 = undefined;
    aegis.encrypt(out[nonce_len + tag_len ..], &tag, plaintext, aad, nonce, key);
    @memcpy(out[nonce_len .. nonce_len + tag_len], &tag);
    return out;
}

/// Decrypts a `[nonce || tag || ciphertext]` blob created by `sealBlob` (caller frees).
pub fn openBlob(
    gpa: Allocator,
    key: [key_len]u8,
    aad: []const u8,
    sealed: []const u8,
) store.Error![]u8 {
    if (sealed.len < nonce_len + tag_len) return error.CorruptSession;
    const nonce: [nonce_len]u8 = sealed[0..nonce_len].*;
    const tag: [tag_len]u8 = sealed[nonce_len .. nonce_len + tag_len].*;
    const ct = sealed[nonce_len + tag_len ..];
    const pt = gpa.alloc(u8, ct.len) catch return error.OutOfMemory;
    errdefer gpa.free(pt);
    aegis.decrypt(pt, ct, tag, aad, nonce, key) catch return error.CorruptSession;
    return pt;
}

/// Re-wraps a single session's `DEK_session` under a guest passphrase (`Argon2id` + `Aegis256`)
/// for pinpoint sharing without revealing `MK` or sibling sessions.
pub fn exportSessionDek(
    gpa: Allocator,
    io: std.Io,
    sid: []const u8,
    dek: [key_len]u8,
    guest_passphrase: []const u8,
    opts: Argon2Opts,
) store.Error!OwnedSessionExport {
    if (guest_passphrase.len == 0) return error.InvalidPassphrase;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var salt: [salt_len]u8 = undefined;
    io.random(&salt);
    var kek: [key_len]u8 = undefined;
    defer std.crypto.secureZero(u8, &kek);
    argon2.kdf(gpa, &kek, guest_passphrase, &salt, opts.toParams(), .argon2id, io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptSession,
    };

    var nonce: [nonce_len]u8 = undefined;
    io.random(&nonce);
    var ct: [key_len]u8 = undefined;
    var tag: [tag_len]u8 = undefined;
    var aad_buf: [128]u8 = undefined;
    const aad = std.mem.print(&aad_buf, "tau-share-v1:{s}", .{sid}) catch return error.InvalidSessionId;
    aegis.encrypt(&ct, &tag, &dek, aad, nonce, kek);

    const payload: protocol.vault.VaultExportSessionResponse = .{
        .session_id = a.dupe(u8, sid) catch return error.OutOfMemory,
        .wrapped_dek_b64 = try encodeB64Alloc(a, &ct),
        .salt_b64 = try encodeB64Alloc(a, &salt),
        .nonce_b64 = try encodeB64Alloc(a, &nonce),
        .tag_b64 = try encodeB64Alloc(a, &tag),
        .argon2_t = opts.t,
        .argon2_m = opts.m,
        .argon2_p = opts.p,
    };
    return .{
        .arena = arena,
        .payload = payload,
    };
}

/// Verifies and unwraps a pinpoint session export envelope using `guest_passphrase`.
pub fn unwrapExportedDek(
    gpa: Allocator,
    io: std.Io,
    exported: protocol.vault.VaultExportSessionResponse,
    guest_passphrase: []const u8,
) store.Error![key_len]u8 {
    var salt: [salt_len]u8 = undefined;
    var nonce: [nonce_len]u8 = undefined;
    var ct: [key_len]u8 = undefined;
    var tag: [tag_len]u8 = undefined;
    decodeFixedB64(salt_len, exported.salt_b64, &salt) catch return error.CorruptSession;
    decodeFixedB64(nonce_len, exported.nonce_b64, &nonce) catch return error.CorruptSession;
    decodeFixedB64(key_len, exported.wrapped_dek_b64, &ct) catch return error.CorruptSession;
    decodeFixedB64(tag_len, exported.tag_b64, &tag) catch return error.CorruptSession;

    var kek: [key_len]u8 = undefined;
    defer std.crypto.secureZero(u8, &kek);
    const params: argon2.Params = .{ .t = exported.argon2_t, .m = exported.argon2_m, .p = exported.argon2_p };
    argon2.kdf(gpa, &kek, guest_passphrase, &salt, params, .argon2id, io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptSession,
    };

    var aad_buf: [128]u8 = undefined;
    const aad = std.mem.print(&aad_buf, "tau-share-v1:{s}", .{exported.session_id}) catch return error.InvalidSessionId;
    var dek: [key_len]u8 = undefined;
    aegis.decrypt(&dek, &ct, tag, aad, nonce, kek) catch return error.InvalidPassphrase;
    return dek;
}

/// Formats `<dir_path>/vault.json`.
pub fn vaultPath(gpa: Allocator, dir_path: []const u8) Allocator.Error![]u8 {
    return gpa.print("{s}/vault.json", .{dir_path});
}

/// Encodes `raw` to standard base64 using allocator `a`.
pub fn encodeB64Alloc(a: Allocator, raw: []const u8) store.Error![]u8 {
    const n = std.base64.standard.Encoder.calcSize(raw.len);
    const out = a.alloc(u8, n) catch return error.OutOfMemory;
    _ = std.base64.standard.Encoder.encode(out, raw);
    return out;
}

/// Decodes a standard base64 string into a fixed-length byte array `out`.
pub fn decodeFixedB64(comptime n: usize, b64: []const u8, out: *[n]u8) error{InvalidBase64}!void {
    const sz = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidBase64;
    if (sz != n) return error.InvalidBase64;
    std.base64.standard.Decoder.decode(out, b64) catch return error.InvalidBase64;
}

fn makePassphraseSlot(
    a: Allocator,
    gpa: Allocator,
    io: std.Io,
    slot_id: []const u8,
    label: []const u8,
    now_s: i64,
    passphrase: []const u8,
    opts: Argon2Opts,
    mk: [key_len]u8,
) store.Error!KeySlot {
    var salt: [salt_len]u8 = undefined;
    io.random(&salt);
    var kek: [key_len]u8 = undefined;
    defer std.crypto.secureZero(u8, &kek);
    argon2.kdf(gpa, &kek, passphrase, &salt, opts.toParams(), .argon2id, io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptSession,
    };

    var nonce: [nonce_len]u8 = undefined;
    io.random(&nonce);
    var ct: [key_len]u8 = undefined;
    var tag: [tag_len]u8 = undefined;
    var aad_buf: [96]u8 = undefined;
    const aad = std.mem.print(&aad_buf, "tau-vault-slot-v1:{s}", .{slot_id}) catch return error.CorruptSession;
    aegis.encrypt(&ct, &tag, &mk, aad, nonce, kek);

    return .{
        .id = slot_id,
        .kind = protocol.vault.SlotKind.passphrase.label(),
        .label = a.dupe(u8, label) catch return error.OutOfMemory,
        .created_ts = now_s,
        .salt_b64 = try encodeB64Alloc(a, &salt),
        .argon2_t = opts.t,
        .argon2_m = opts.m,
        .argon2_p = opts.p,
        .nonce_b64 = try encodeB64Alloc(a, &nonce),
        .wrapped_mk_b64 = try encodeB64Alloc(a, &ct),
        .tag_b64 = try encodeB64Alloc(a, &tag),
    };
}

fn makeRawKekSlot(
    a: Allocator,
    io: std.Io,
    slot_id: []const u8,
    kind: protocol.vault.SlotKind,
    label: []const u8,
    now_s: i64,
    kek: [key_len]u8,
    mk: [key_len]u8,
) store.Error!KeySlot {
    var nonce: [nonce_len]u8 = undefined;
    io.random(&nonce);
    var ct: [key_len]u8 = undefined;
    var tag: [tag_len]u8 = undefined;
    var aad_buf: [96]u8 = undefined;
    const aad = std.mem.print(&aad_buf, "tau-vault-slot-v1:{s}", .{slot_id}) catch return error.CorruptSession;
    aegis.encrypt(&ct, &tag, &mk, aad, nonce, kek);

    return .{
        .id = slot_id,
        .kind = kind.label(),
        .label = a.dupe(u8, label) catch return error.OutOfMemory,
        .created_ts = now_s,
        .nonce_b64 = try encodeB64Alloc(a, &nonce),
        .wrapped_mk_b64 = try encodeB64Alloc(a, &ct),
        .tag_b64 = try encodeB64Alloc(a, &tag),
    };
}

fn tryUnwrapMasterKey(slot: KeySlot, kek: [key_len]u8) ?[key_len]u8 {
    var nonce: [nonce_len]u8 = undefined;
    var ct: [key_len]u8 = undefined;
    var tag: [tag_len]u8 = undefined;
    decodeFixedB64(nonce_len, slot.nonce_b64, &nonce) catch return null;
    decodeFixedB64(key_len, slot.wrapped_mk_b64, &ct) catch return null;
    decodeFixedB64(tag_len, slot.tag_b64, &tag) catch return null;

    var aad_buf: [96]u8 = undefined;
    const aad = std.mem.print(&aad_buf, "tau-vault-slot-v1:{s}", .{slot.id}) catch return null;
    var mk: [key_len]u8 = undefined;
    aegis.decrypt(&mk, &ct, tag, aad, nonce, kek) catch return null;
    return mk;
}

fn loadVaultFile(gpa: Allocator, io: std.Io, dir_path: []const u8) store.Error!OwnedVaultFile {
    const vpath = vaultPath(gpa, dir_path) catch return error.OutOfMemory;
    defer gpa.free(vpath);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, vpath, gpa, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.VaultNotInitialized,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(raw);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const doc = std.json.parseFromSliceLeaky(VaultFile, arena.allocator(), raw, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptSession,
    };
    return .{ .arena = arena, .doc = doc };
}

fn writeVaultFileAtomic(gpa: Allocator, io: std.Io, dir_path: []const u8, doc: VaultFile) store.Error!void {
    const final_path = vaultPath(gpa, dir_path) catch return error.OutOfMemory;
    defer gpa.free(final_path);
    const tmp_path = gpa.print("{s}.tmp", .{final_path}) catch return error.OutOfMemory;
    defer gpa.free(tmp_path);

    const body = std.json.Stringify.valueAlloc(gpa, doc, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    defer gpa.free(body);

    {
        var f = std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true }) catch return error.IoFailed;
        defer f.close(io);
        var wbuf: [1024]u8 = undefined;
        var w = f.writer(io, &wbuf);
        w.interface.writeAll(body) catch return error.IoFailed;
        w.interface.writeAll("\n") catch return error.IoFailed;
        w.interface.flush() catch return error.IoFailed;
    }
    std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), final_path, io) catch return error.IoFailed;
}
