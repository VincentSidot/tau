//! Shared wire types for encrypted-at-rest session vault (`#32`) and Neutrino L3 KV key sync (`#160`).
//! Pure data definitions with zero crypto or I/O logic.

const std = @import("std");

/// Persistence / privacy mode for a `tau` session (`#32`).
pub const SessionMode = enum {
    /// AEAD-encrypted `<sid>.jsonl.enc`, `<sid>.refs.json.enc`, `<sid>.media/*.enc` + encrypted L3 KV.
    encrypted,
    /// Strictly RAM-only (`p-*`, zero disk writes) + `no_disk_cache: true` on Neutrino.
    private,
    /// Cleartext `<sid>.jsonl` + `.refs.json` + `.media/` (opt-in `--plain` or pre-vault legacy).
    plain,

    /// Lowercase wire name.
    pub fn label(self: SessionMode) []const u8 {
        return @tagName(self);
    }

    /// Parses `"encrypted"`, `"private"`, or `"plain"`.
    pub fn parse(raw: []const u8) ?SessionMode {
        if (std.mem.eql(u8, raw, "encrypted")) return .encrypted;
        if (std.mem.eql(u8, raw, "private")) return .private;
        if (std.mem.eql(u8, raw, "plain")) return .plain;
        return null;
    }
};

/// Key-slot authentication mechanism stored in `<data_dir>/vault.json`.
pub const SlotKind = enum {
    passphrase,
    os_keyring,
    webauthn_prf,

    /// Lowercase wire label.
    pub fn label(self: SlotKind) []const u8 {
        return @tagName(self);
    }

    /// Parses `"passphrase"`, `"os_keyring"`, or `"webauthn_prf"`.
    pub fn parse(raw: []const u8) ?SlotKind {
        if (std.mem.eql(u8, raw, "passphrase")) return .passphrase;
        if (std.mem.eql(u8, raw, "os_keyring")) return .os_keyring;
        if (std.mem.eql(u8, raw, "webauthn_prf")) return .webauthn_prf;
        return null;
    }
};

/// Public metadata for one key slot returned by `GET /vault/status` (never contains secret bytes).
pub const VaultSlotInfo = struct {
    id: []const u8,
    kind: []const u8,
    label: []const u8 = "",
    created_ts: i64 = 0,
};

/// Response body for `GET /vault/status` (and unlock/init/lock state snapshots).
pub const VaultStatusResponse = struct {
    initialized: bool,
    unlocked: bool,
    kv_key_id: ?[]const u8 = null,
    neutrino_synced: bool = false,
    encrypted_sessions: u32 = 0,
    plain_sessions: u32 = 0,
    slots: []const VaultSlotInfo = &.{},
};

/// Request body for `POST /vault/init`.
pub const VaultInitRequest = struct {
    passphrase: []const u8,
    label: ?[]const u8 = null,
    argon2_t: ?u32 = null,
    argon2_m: ?u32 = null,
    argon2_p: ?u24 = null,
};

/// Request body for `POST /vault/unlock` (passphrase OR raw 32-byte `kek_b64` from OS keyring / WebAuthn PRF).
pub const VaultUnlockRequest = struct {
    passphrase: ?[]const u8 = null,
    kek_b64: ?[]const u8 = null,
    slot_id: ?[]const u8 = null,
};

/// Request body for `POST /vault/slots`.
pub const VaultAddSlotRequest = struct {
    kind: []const u8,
    label: ?[]const u8 = null,
    passphrase: ?[]const u8 = null,
    kek_b64: ?[]const u8 = null,
    argon2_t: ?u32 = null,
    argon2_m: ?u32 = null,
    argon2_p: ?u24 = null,
};

/// Response body for `POST /vault/slots`.
pub const VaultAddSlotResponse = struct {
    ok: bool = true,
    slot: VaultSlotInfo,
};

/// Response body for `POST /vault/migrate`.
pub const VaultMigrateResponse = struct {
    ok: bool = true,
    migrated: u32,
    skipped: u32,
    failed: u32,
};

/// Request body for `POST /vault/export-session` (pinpoint single-session DEK re-wrapping).
pub const VaultExportSessionRequest = struct {
    session_id: []const u8,
    passphrase: []const u8,
    argon2_t: ?u32 = null,
    argon2_m: ?u32 = null,
    argon2_p: ?u24 = null,
};

/// Response body for `POST /vault/export-session`: contains ONLY the re-wrapped per-session DEK
/// (never exposes Master Key `MK` or any sibling session).
pub const VaultExportSessionResponse = struct {
    session_id: []const u8,
    wrapped_dek_b64: []const u8,
    salt_b64: []const u8,
    nonce_b64: []const u8,
    tag_b64: []const u8,
    argon2_t: u32,
    argon2_m: u32,
    argon2_p: u24,
};

/// Request payload sent by `tau` to Neutrino `POST /v1/cache/key` (`neutrino #160`).
pub const NeutrinoCacheKeyRequest = struct {
    key_b64: []const u8,
    key_id: []const u8,
};

/// Request body for `POST /vault/grants` (create a temporary read-only session review link).
pub const CreateGrantRequest = struct {
    session_id: []const u8,
    /// Lifetime in seconds (default `1800` = 30m, clamped to `[30, 86400]`).
    ttl_seconds: ?u64 = null,
    /// When `true`, freezes visibility at the current `next_seq` so later messages are hidden.
    frozen: bool = false,
    label: ?[]const u8 = null,
};

/// Public metadata for an active temporary share grant (never exposes raw token).
pub const ShareGrantInfo = struct {
    id: []const u8,
    session_id: []const u8,
    label: []const u8 = "",
    created_ts: i64,
    expires_ts: i64,
    max_seq: ?u32 = null,
};

/// Response body for `POST /vault/grants` (raw `token` returned once at creation).
pub const CreateGrantResponse = struct {
    ok: bool = true,
    token: []const u8,
    grant: ShareGrantInfo,
};

/// Response body for `GET /vault/grants`.
pub const GrantsListResponse = struct {
    grants: []const ShareGrantInfo,
};

test "SessionMode and SlotKind parse round-trip" {
    try std.testing.expectEqual(SessionMode.encrypted, SessionMode.parse("encrypted").?);
    try std.testing.expectEqual(SessionMode.private, SessionMode.parse("private").?);
    try std.testing.expectEqual(SessionMode.plain, SessionMode.parse("plain").?);
    try std.testing.expect(SessionMode.parse("bogus") == null);

    try std.testing.expectEqual(SlotKind.passphrase, SlotKind.parse("passphrase").?);
    try std.testing.expectEqual(SlotKind.os_keyring, SlotKind.parse("os_keyring").?);
    try std.testing.expectEqual(SlotKind.webauthn_prf, SlotKind.parse("webauthn_prf").?);
    try std.testing.expect(SlotKind.parse("bogus") == null);
}
