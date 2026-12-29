//! HTTP handlers for encrypted session vault lifecycle (`#32`):
//! `GET /vault/status`, `POST /vault/init`, `POST /vault/unlock`, `POST /vault/lock`,
//! `POST /vault/slots`, `DELETE /vault/slots/:id`, `POST /vault/migrate`,
//! and `POST /vault/export-session`.
//!
//! Raw passphrases and key material are never logged and are wiped with
//! `std.crypto.secureZero` as soon as request processing finishes.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const grants = @import("grants.zig");

const Allocator = std.mem.Allocator;

/// Dispatches `/vault/*` routes.
pub fn dispatch(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
    path: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!bool {
    if (method == .GET and std.mem.eql(u8, path, "/vault/status")) {
        try handleStatus(d, req, false);
        return true;
    }
    if (method == .POST and std.mem.eql(u8, path, "/vault/init")) {
        try handleInit(d, req);
        return true;
    }
    if (method == .POST and std.mem.eql(u8, path, "/vault/unlock")) {
        try handleUnlock(d, req);
        return true;
    }
    if (method == .POST and std.mem.eql(u8, path, "/vault/lock")) {
        try handleLock(d, req);
        return true;
    }
    if (method == .POST and std.mem.eql(u8, path, "/vault/slots")) {
        try handleAddSlot(d, req);
        return true;
    }
    if (method == .DELETE and std.mem.startsWith(u8, path, "/vault/slots/")) {
        const slot_id = path["/vault/slots/".len..];
        if (slot_id.len > 0) {
            try handleDeleteSlot(d, req, slot_id);
            return true;
        }
    }
    if (method == .POST and std.mem.eql(u8, path, "/vault/migrate")) {
        try handleMigrate(d, req);
        return true;
    }
    if (method == .POST and std.mem.eql(u8, path, "/vault/export-session")) {
        try handleExportSession(d, req);
        return true;
    }
    if (method == .POST and std.mem.eql(u8, path, "/vault/grants")) {
        try grants.handleCreateGrant(d, req);
        return true;
    }
    if (method == .GET and std.mem.eql(u8, path, "/vault/grants")) {
        try grants.handleListGrants(d, req);
        return true;
    }
    if (method == .DELETE and std.mem.startsWith(u8, path, "/vault/grants/")) {
        const gid = path["/vault/grants/".len..];
        if (gid.len > 0) {
            try grants.handleRevokeGrant(d, req, gid);
            return true;
        }
    }
    if (method == .GET and std.mem.eql(u8, path, "/vault/orphan-artifacts")) {
        var orphans = store.artifacts.listOrphanArtifacts(&d.engine.store, d.gpa) catch |err| {
            try routes.respondStoreError(d.gpa, req, err);
            return true;
        };
        defer orphans.deinit();
        const OrphanResp = struct { orphans: []const []const u8 };
        try routes.respondJson(d.gpa, req, .ok, OrphanResp{ .orphans = orphans.ids });
        return true;
    }
    if (method == .DELETE and std.mem.startsWith(u8, path, "/vault/orphan-artifacts/")) {
        const sid = path["/vault/orphan-artifacts/".len..];
        const deleted = store.artifacts.deleteOrphanArtifact(&d.engine.store, sid) catch |err| {
            try routes.respondStoreError(d.gpa, req, err);
            return true;
        };
        if (!deleted) {
            try routes.respondError(d.gpa, req, .not_found, "orphan artifact directory not found");
            return true;
        }
        try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
        return true;
    }
    return false;
}

fn handleStatus(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    neutrino_synced: bool,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const flags = d.engine.store.vaultFlags();
    const counts = d.engine.store.sessionCountsByEncryption();
    var slots = d.engine.store.vaultListSlots() catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer slots.deinit();

    var key_b64: [44]u8 = undefined;
    defer std.crypto.secureZero(u8, &key_b64);
    var kv_id_buf: [store.vault.kv_key_id_len]u8 = undefined;
    const kv_key_id: ?[]const u8 = if (d.engine.store.copyNeutrinoKvKey(&key_b64, &kv_id_buf)) &kv_id_buf else null;

    const payload: protocol.vault.VaultStatusResponse = .{
        .initialized = flags.initialized,
        .unlocked = flags.unlocked,
        .kv_key_id = kv_key_id,
        .neutrino_synced = neutrino_synced,
        .encrypted_sessions = counts.encrypted,
        .plain_sessions = counts.plain,
        .slots = slots.items,
    };
    try routes.respondJson(d.gpa, req, .ok, payload);
}

fn handleInit(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBodyLimited(d.gpa, req, 64 * 1024)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer {
        std.crypto.secureZero(u8, body);
        d.gpa.free(body);
    }

    const parsed = std.json.parseFromSlice(protocol.vault.VaultInitRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    const opts: store.vault.Argon2Opts = .{
        .t = parsed.value.argon2_t orelse store.vault.default_argon2_t,
        .m = parsed.value.argon2_m orelse store.vault.default_argon2_m,
        .p = parsed.value.argon2_p orelse store.vault.default_argon2_p,
    };
    d.engine.store.vaultInit(parsed.value.passphrase, parsed.value.label, opts) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };

    const synced = d.engine.syncVaultKeyToNeutrino(d.activeLlmClient());
    try handleStatus(d, req, synced);
}

fn handleUnlock(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBodyLimited(d.gpa, req, 64 * 1024)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer {
        std.crypto.secureZero(u8, body);
        d.gpa.free(body);
    }

    const parsed = std.json.parseFromSlice(protocol.vault.VaultUnlockRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    d.engine.store.vaultUnlock(parsed.value.passphrase, parsed.value.kek_b64, parsed.value.slot_id) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    _ = d.reapEmptySessionsNow();

    const synced = d.engine.syncVaultKeyToNeutrino(d.activeLlmClient());
    try handleStatus(d, req, synced);
}

fn handleLock(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    d.grants.revokeAll(d.gpa, d.io);
    d.runs.dropAllOnVaultLock();
    d.notify.scrubOnVaultLock();
    d.engine.store.vaultLock();
    _ = d.engine.clearVaultKeyOnNeutrino(d.gpa, d.activeLlmClient());
    try handleStatus(d, req, false);
}

fn handleAddSlot(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBodyLimited(d.gpa, req, 64 * 1024)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer {
        std.crypto.secureZero(u8, body);
        d.gpa.free(body);
    }

    const parsed = std.json.parseFromSlice(protocol.vault.VaultAddSlotRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    const kind = protocol.vault.SlotKind.parse(parsed.value.kind) orelse {
        try routes.respondError(d.gpa, req, .bad_request, "invalid slot kind (expected passphrase|os_keyring|webauthn_prf)");
        return;
    };
    const opts: store.vault.Argon2Opts = .{
        .t = parsed.value.argon2_t orelse store.vault.default_argon2_t,
        .m = parsed.value.argon2_m orelse store.vault.default_argon2_m,
        .p = parsed.value.argon2_p orelse store.vault.default_argon2_p,
    };

    const slot_id = d.engine.store.vaultAddSlot(
        kind,
        parsed.value.label,
        parsed.value.passphrase,
        parsed.value.kek_b64,
        opts,
    ) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer d.gpa.free(slot_id);

    const payload: protocol.vault.VaultAddSlotResponse = .{
        .slot = .{
            .id = slot_id,
            .kind = kind.label(),
            .label = parsed.value.label orelse kind.label(),
        },
    };
    try routes.respondJson(d.gpa, req, .created, payload);
}

fn handleDeleteSlot(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    slot_id: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    d.engine.store.vaultRemoveSlot(slot_id) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
}

fn handleMigrate(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    const res = d.engine.store.vaultMigrate() catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    try routes.respondJson(d.gpa, req, .ok, res);
}

fn handleExportSession(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBodyLimited(d.gpa, req, 64 * 1024)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer {
        std.crypto.secureZero(u8, body);
        d.gpa.free(body);
    }

    const parsed = std.json.parseFromSlice(protocol.vault.VaultExportSessionRequest, d.gpa, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();

    const opts: store.vault.Argon2Opts = .{
        .t = parsed.value.argon2_t orelse store.vault.default_argon2_t,
        .m = parsed.value.argon2_m orelse store.vault.default_argon2_m,
        .p = parsed.value.argon2_p orelse store.vault.default_argon2_p,
    };

    var exported = d.engine.store.vaultExportSession(parsed.value.session_id, parsed.value.passphrase, opts) catch |err| {
        try routes.respondStoreError(d.gpa, req, err);
        return;
    };
    defer exported.deinit();
    try routes.respondJson(d.gpa, req, .ok, exported.payload);
}
