---
id: 32
title: Encrypted-at-rest session vault (envelope DEK per session, key slots: passphrase/OS keyring/WebAuthn PRF, encrypted/private/plain modes)
status: CLOSED
priority: high
area: store
target: vault-crypto
created: 2026-12-25
---

## Description

### Motivation & Goals

Protect all persisted `tau` sessions (`.jsonl`, `.refs.json`, `.media/*`, and session metadata such as titles/projects) **at rest on disk** using pure-Zig `std.crypto` (zero external dependencies), while preserving:
- Append-only `O(1)` writes and fast session reads,
- Zero-friction desktop UX via OS Keyring (Linux Secret Service / macOS Keychain),
- Zero-knowledge mobile/web unlock via Passphrase or **WebAuthn PRF (`hmac-secret`)** Passkey (Face ID / Touch ID over private HTTPS),
- Pinpoint single-session sharing & independent high-sensitivity sessions via **Envelope Encryption** (per-session DEK),
- Full end-to-end alignment with `neutrino #160` (encrypted L3 NVMe KV cache + `no_disk_cache: true` for `--private` sessions).

### 3-Mode Session Privacy Model

| Mode | Default? | Disk (`tau`) | L3 NVMe KV (`neutrino #160`) | Use case |
|---|---|---|---|---|
| `encrypted` | **Default** once vault is initialized | `<sid>.jsonl.enc`, `<sid>.refs.json.enc`, `<sid>.media/*.enc` (per-session DEK) | Encrypted with vault or session KV key | All normal sessions (chat, imagine, chantier) |
| `private` (`--private`, `p-*`) | Opt-in | **Zero disk writes** (RAM-only `MemStore`) | `no_disk_cache: true` (never flushed to NVMe) | Ephemeral sessions; remains usable even when vault is locked |
| `plain` (`--plain`) | Opt-in | Cleartext `<sid>.jsonl` + `<sid>.media/` | Standard L3 | Debug, benchmarks, `jq`/scripts, explicitly shareable cleartext logs |

Fresh installs / CI / tests without an initialized vault retain current behavior until `tau vault init`.

### Cryptographic Architecture (`std.crypto`, zero deps)

1. **Master Vault (`<data_dir>/vault.json`) — LUKS-style Key Slots**:
   - Generates a random 256-bit Master Key (`MK`).
   - Stores `MK` wrapped (`Aegis256` or `ChaCha20Poly1305`) in 1..N independent key slots:
     - **Slot type `passphrase`**: `Argon2id` (`std.crypto.pwhash.argon2`) -> KEK -> wraps `MK` (mandatory recovery fallback).
     - **Slot type `os_keyring`**: 256-bit random secret stored in Linux Secret Service (`org.freedesktop.secrets` via GNOME Keyring / KWallet / `secret-tool`) or macOS Keychain (`security`), enabling automatic desktop unlock at login.
     - **Slot type `webauthn_prf`**: KEK derived client-side via WebAuthn PRF (`hmac-secret`) extension (Face ID / Touch ID on iOS/iPadOS 18+ over private HTTPS) -> sent over authenticated channel to `POST /vault/unlock`.
   - In-memory `MK` is held only while unlocked and explicitly zeroized (`std.crypto.secureZero`) on `lock` / `deinit` / optional inactivity auto-lock.

2. **Per-Session Envelope Encryption (`DEK_session`)**:
   - Every encrypted session generates a random 256-bit `DEK_session`.
   - `<sid>.refs.json.enc` header stores `DEK_session` wrapped for 1..N recipients:
     - Default: wrapped under vault `MK` (unlocking vault opens all normal sessions transparently).
     - **Pinpoint share / export**: re-wrap only `DEK_session` for a guest passphrase/pubkey without exposing `MK` or any other session.
     - **Standalone sensitive session**: wrap `DEK_session` under a session-specific secret instead of `MK` (stays locked even when main vault is open).

3. **Framed Append-Only Storage (`src/store/vault.zig`)**:
   - `<sid>.jsonl.enc`: each JSONL record is encrypted independently in append-only framing (`nonce || ciphertext || tag`) with AAD = `sid || seq_number` (prevents truncation/reordering while keeping `O(1)` appends).
   - `<sid>.refs.json.enc`: atomic `.tmp` + rename AEAD blob (also stores session `title`, `project`, `pinned`, `archived`, `kind` so UI metadata is encrypted with the session).
   - `<sid>.media/<hmac>.<ext>.enc`: sidecar binary media encrypted with AEAD; filename derived via `HMAC-SHA256(DEK_session, raw_bytes)` to avoid leaking cross-session content hashes.

4. **Daemon & CLI Surface**:
   - HTTP routes: `GET /vault/status`, `POST /vault/init`, `POST /vault/unlock`, `POST /vault/lock`, `POST /vault/slots`, `DELETE /vault/slots/:id`, `POST /vault/migrate`.
   - Locked daemon returns `423 Locked` on encrypted `/sessions/*` endpoints while still allowing `--private` RAM sessions and `/health`.
   - CLI: `tau vault init|status|unlock|lock|migrate|add-slot|export-session` and `--plain` flag on session creation.
   - Neutrino integration (`neutrino #160` — shared HTTP contract):
     - On `POST /vault/unlock` (and whenever `GET /v1/cache/key` or response header `X-Neutrino-Kv-Key-Status: missing` signals a Neutrino restart): derive `KV_KEY = HKDF-SHA256(ikm = MK, salt = "neutrino-l3-kv-v1", info = "vault")`, `key_id = "vault:" ++ hex(SHA256(KV_KEY)[0..8])`, and push `POST /v1/cache/key` with `{"key_b64": "<b64(KV_KEY)>", "key_id": "<key_id>"}` (and `DELETE /v1/cache/key` on `POST /vault/lock`).
     - Standalone sensitive sessions optionally derive `KV_KEY_S = HKDF-SHA256(DEK_session, "neutrino-l3-kv-v1", sid)` with `key_id = "sess:" ++ hex(SHA256(KV_KEY_S)[0..8])`.
     - Top-level JSON fields on `/v1/chat/completions`, `/v1/completions`, `/v1/sessions`:
       - `encrypted` mode: `"kv_key_id": "<key_id>"` (never falls back to cleartext on Neutrino; optional `"kv_key_strict": true` → `423 Locked`).
       - `private` mode: `"no_disk_cache": true` (RAM-only L2, 0 bytes written to NVMe).
       - `plain` mode: neither set (cleartext L3 unless Neutrino runs `--kv-require-key`).
     - Capability check via `GET /v1/capabilities` (`"kv_encryption": true`, `"no_disk_cache": true`).

### Acceptance Criteria

- [x] `src/store/vault.zig` implements multi-slot `vault.json` (`passphrase`, `os_keyring`, `webauthn_prf`), Argon2id KDF, AEAD envelope DEK per session, and secure zeroization on lock/deinit.
- [x] Append-only `<sid>.jsonl.enc`, atomic `<sid>.refs.json.enc`, and `<sid>.media/*.enc` round-trip with tamper detection (modified byte / reordered line -> `CorruptSession`).
- [x] Three session modes (`encrypted` default when vault exists, `private` RAM-only + `no_disk_cache`, `plain` opt-in) work cleanly; locked vault returns `423 Locked` for encrypted sessions while allowing `private`.
- [x] `tau vault migrate` encrypts existing cleartext sessions atomically.
- [x] `tau vault export-session` / single-session DEK re-wrapping enables pinpoint sharing without exposing `MK` or sibling sessions.
- [x] Deterministic `std.testing.allocator` zero-leak unit tests + OOM checks in `src/store/` and `src/daemon/`.

## Log

- 2026-12-25 created (OPEN) — paired with `neutrino #160`
- 2026-12-25 implemented pure-Zig session vault (`protocol/vault.zig`, `store/vault*.zig`, `llm/` + `core/` Neutrino `#160` sync, `daemon/vault_routes.zig`, `cli/vault_cmd.zig`, unit/tamper/OOM/HTTP tests); `zig build qa` green (0 lint warnings, linux + macos cross-compile, `<=1000L` budget)
- 2026-12-25 OPEN -> CLOSED: implemented pure-Zig session vault, 3-mode privacy, Neutrino #160 L3 KV sync, CLI & daemon routes; zig build qa green

## Attachments

## Code references

<!-- refs:auto — regenerated by tools/ticket.py; do not edit below -->
<!-- /refs:auto -->
