//! `tau vault` CLI subcommand implementation (`#32`).
//! Handles `status`, `init`, `unlock`, `lock`, `migrate`, `add-slot`, `rm-slot`,
//! and `export-session`, including optional OS keyring (`secret-tool` / `security`)
//! integration and explicit `std.crypto.secureZero` wiping of secret buffers.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const http = @import("http");
const render = @import("render.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.vault_cmd);

/// Sub-action for `tau vault <action>`.
pub const VaultAction = enum {
    status,
    init,
    unlock,
    lock,
    migrate,
    add_slot,
    rm_slot,
    export_session,
    grant,
    grants,
    revoke,
    orphans,
};

/// Parsed options for `tau vault` (excluding shared `ConnOpts`).
pub const VaultOptions = struct {
    action: VaultAction = .status,
    passphrase: ?[]const u8 = null,
    kek_b64: ?[]const u8 = null,
    slot_id: ?[]const u8 = null,
    label: ?[]const u8 = null,
    kind: protocol.vault.SlotKind = .passphrase,
    session_id: ?[]const u8 = null,
    use_os_keyring: bool = false,
    ttl_seconds: ?u64 = null,
    frozen: bool = false,
    grant_id: ?[]const u8 = null,
    delete_orphan: ?[]const u8 = null,
    confirm_yes: bool = false,
};

/// Executes a `tau vault` command against `endpoint` and returns a POSIX exit code.
pub fn runVault(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    endpoint: protocol.Endpoint,
    json: bool,
    opt: VaultOptions,
) u8 {
    return switch (opt.action) {
        .status => runStatus(gpa, io, endpoint, json),
        .init => runInit(gpa, io, environ_map, endpoint, json, opt),
        .unlock => runUnlock(gpa, io, environ_map, endpoint, json, opt),
        .lock => runLock(gpa, io, endpoint, json),
        .migrate => runMigrate(gpa, io, endpoint, json),
        .add_slot => runAddSlot(gpa, io, environ_map, endpoint, json, opt),
        .rm_slot => runRmSlot(gpa, io, endpoint, json, opt),
        .export_session => runExportSession(gpa, io, environ_map, endpoint, json, opt),
        .grant => runGrant(gpa, io, endpoint, json, opt),
        .grants => runGrantsList(gpa, io, endpoint, json),
        .revoke => runRevoke(gpa, io, endpoint, json, opt),
        .orphans => runOrphans(gpa, io, endpoint, json, opt),
    };
}

fn reportErr(io: std.Io, err: http.ClientError) u8 {
    render.writeStderr(io, switch (err) {
        error.DaemonNotRunning => "tau: daemon is not running (start with: tau daemon)\n",
        error.SocketPathTooLong => "tau: Unix socket path exceeds 108 bytes\n",
        error.InvalidAddress => "tau: invalid daemon host address\n",
        error.MalformedResponse => "tau: malformed HTTP response from daemon\n",
        error.HttpError => "tau: daemon returned an HTTP error\n",
        error.IoFailed => "tau: communication error with daemon\n",
        error.OutOfMemory => "tau: out of memory\n",
    });
    return 1;
}

fn runStatus(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, json: bool) u8 {
    var resp = http.requestJson(gpa, io, endpoint, "GET", "/vault/status", null) catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    if (json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.vault.VaultStatusResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    const s = parsed.value;
    var buf: [320]u8 = undefined;
    const state_str: []const u8 = if (!s.initialized) "uninitialized" else if (s.unlocked) "unlocked" else "locked";
    const line = std.mem.print(&buf, "vault={s} slots={d} encrypted={d} plain={d} kv_key={s} neutrino_synced={}\n", .{
        state_str,
        s.slots.len,
        s.encrypted_sessions,
        s.plain_sessions,
        s.kv_key_id orelse "none",
        s.neutrino_synced,
    }) catch "vault\n";
    render.writeStdout(io, line);
    for (s.slots) |slot| {
        const sline = std.mem.print(&buf, "  slot {s}\tkind={s}\tlabel={s}\n", .{
            slot.id,
            slot.kind,
            if (slot.label.len > 0) slot.label else "-",
        }) catch continue;
        render.writeStdout(io, sline);
    }
    return 0;
}

fn runInit(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    endpoint: protocol.Endpoint,
    json: bool,
    opt: VaultOptions,
) u8 {
    var owned_pw: ?[]u8 = null;
    defer if (owned_pw) |pw| {
        std.crypto.secureZero(u8, pw);
        gpa.free(pw);
    };
    const pw = resolvePassphrase(gpa, io, environ_map, opt.passphrase, "New vault passphrase: ", &owned_pw) orelse {
        render.writeStderr(io, "tau vault init: passphrase required (pass --passphrase, TAU_VAULT_PASSPHRASE, or enter interactively)\n");
        return 2;
    };

    const body = std.json.Stringify.valueAlloc(gpa, protocol.vault.VaultInitRequest{
        .passphrase = pw,
        .label = opt.label,
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer {
        std.crypto.secureZero(u8, body);
        gpa.free(body);
    }

    var resp = http.requestJson(gpa, io, endpoint, "POST", "/vault/init", body) catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    if (json or (resp.status != 200 and resp.status != 201)) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200 or resp.status == 201) 0 else 1;
    }
    render.writeStdout(io, "vault initialized and unlocked\n");
    return 0;
}

fn runUnlock(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    endpoint: protocol.Endpoint,
    json: bool,
    opt: VaultOptions,
) u8 {
    var owned_pw: ?[]u8 = null;
    defer if (owned_pw) |pw| {
        std.crypto.secureZero(u8, pw);
        gpa.free(pw);
    };
    var owned_kek: ?[]u8 = null;
    defer if (owned_kek) |k| {
        std.crypto.secureZero(u8, k);
        gpa.free(k);
    };

    var pw_opt: ?[]const u8 = opt.passphrase;
    var kek_opt: ?[]const u8 = opt.kek_b64;

    if (opt.use_os_keyring and kek_opt == null) {
        owned_kek = readOsKeyringKek(gpa, io) orelse {
            render.writeStderr(io, "tau vault unlock: failed to read KEK from OS keyring\n");
            return 1;
        };
        kek_opt = owned_kek;
    } else if (pw_opt == null and kek_opt == null) {
        pw_opt = resolvePassphrase(gpa, io, environ_map, null, "Vault passphrase: ", &owned_pw) orelse {
            render.writeStderr(io, "tau vault unlock: passphrase or --kek-b64 / --os-keyring required\n");
            return 2;
        };
    }

    const body = std.json.Stringify.valueAlloc(gpa, protocol.vault.VaultUnlockRequest{
        .passphrase = pw_opt,
        .kek_b64 = kek_opt,
        .slot_id = opt.slot_id,
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer {
        std.crypto.secureZero(u8, body);
        gpa.free(body);
    }

    var resp = http.requestJson(gpa, io, endpoint, "POST", "/vault/unlock", body) catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    if (json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    render.writeStdout(io, "vault unlocked\n");
    return 0;
}

fn runLock(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, json: bool) u8 {
    var resp = http.requestJson(gpa, io, endpoint, "POST", "/vault/lock", "{}") catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    if (json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    render.writeStdout(io, "vault locked\n");
    return 0;
}

fn runMigrate(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, json: bool) u8 {
    var resp = http.requestJson(gpa, io, endpoint, "POST", "/vault/migrate", "{}") catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    if (json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.vault.VaultMigrateResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    var buf: [160]u8 = undefined;
    const line = std.mem.print(&buf, "migrated={d} skipped={d} failed={d}\n", .{
        parsed.value.migrated,
        parsed.value.skipped,
        parsed.value.failed,
    }) catch "migrated\n";
    render.writeStdout(io, line);
    return 0;
}

fn runAddSlot(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    endpoint: protocol.Endpoint,
    json: bool,
    opt: VaultOptions,
) u8 {
    var owned_pw: ?[]u8 = null;
    defer if (owned_pw) |pw| {
        std.crypto.secureZero(u8, pw);
        gpa.free(pw);
    };
    var generated_kek_b64: [44]u8 = undefined;
    defer std.crypto.secureZero(u8, &generated_kek_b64);

    var pw_opt: ?[]const u8 = opt.passphrase;
    var kek_opt: ?[]const u8 = opt.kek_b64;

    if (opt.kind == .passphrase) {
        if (pw_opt == null) {
            pw_opt = resolvePassphrase(gpa, io, environ_map, null, "New slot passphrase: ", &owned_pw) orelse {
                render.writeStderr(io, "tau vault add-slot: passphrase required for passphrase slot\n");
                return 2;
            };
        }
    } else if (opt.kind == .os_keyring and kek_opt == null) {
        var raw_kek: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &raw_kek);
        io.random(&raw_kek);
        const encoded = std.base64.standard.Encoder.encode(&generated_kek_b64, &raw_kek);
        if (!storeOsKeyringKek(io, encoded)) {
            render.writeStderr(io, "tau vault add-slot: failed to store generated KEK in OS keyring (need secret-tool or security)\n");
            return 1;
        }
        kek_opt = encoded;
    } else if (kek_opt == null) {
        render.writeStderr(io, "tau vault add-slot: --kek-b64 required for webauthn_prf slot\n");
        return 2;
    }

    const body = std.json.Stringify.valueAlloc(gpa, protocol.vault.VaultAddSlotRequest{
        .kind = opt.kind.label(),
        .label = opt.label,
        .passphrase = pw_opt,
        .kek_b64 = kek_opt,
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer {
        std.crypto.secureZero(u8, body);
        gpa.free(body);
    }

    var resp = http.requestJson(gpa, io, endpoint, "POST", "/vault/slots", body) catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    if (json or (resp.status != 200 and resp.status != 201)) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200 or resp.status == 201) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.vault.VaultAddSlotResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    var buf: [160]u8 = undefined;
    const line = std.mem.print(&buf, "added slot {s} (kind={s})\n", .{
        parsed.value.slot.id,
        parsed.value.slot.kind,
    }) catch "added slot\n";
    render.writeStdout(io, line);
    return 0;
}

fn runRmSlot(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, json: bool, opt: VaultOptions) u8 {
    const sid = opt.slot_id orelse {
        render.writeStderr(io, "tau vault rm-slot: missing <slot_id>\n");
        return 2;
    };
    const path = gpa.print("/vault/slots/{s}", .{sid}) catch return 1;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, endpoint, "DELETE", path, null) catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    if (json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    render.writeStdout(io, "slot removed\n");
    return 0;
}

fn runExportSession(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    endpoint: protocol.Endpoint,
    json: bool,
    opt: VaultOptions,
) u8 {
    const sid = opt.session_id orelse {
        render.writeStderr(io, "tau vault export-session: missing -s <session_id>\n");
        return 2;
    };
    var owned_pw: ?[]u8 = null;
    defer if (owned_pw) |pw| {
        std.crypto.secureZero(u8, pw);
        gpa.free(pw);
    };
    const pw = resolvePassphrase(gpa, io, environ_map, opt.passphrase, "Export passphrase for session: ", &owned_pw) orelse {
        render.writeStderr(io, "tau vault export-session: passphrase required\n");
        return 2;
    };

    const body = std.json.Stringify.valueAlloc(gpa, protocol.vault.VaultExportSessionRequest{
        .session_id = sid,
        .passphrase = pw,
    }, .{}) catch return 1;
    defer {
        std.crypto.secureZero(u8, body);
        gpa.free(body);
    }

    var resp = http.requestJson(gpa, io, endpoint, "POST", "/vault/export-session", body) catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    _ = json;
    render.writeStdout(io, resp.body);
    render.writeStdout(io, "\n");
    return if (resp.status == 200) 0 else 1;
}

fn runGrant(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, json: bool, opt: VaultOptions) u8 {
    const sid = opt.session_id orelse {
        render.writeStderr(io, "tau vault grant: missing -s <session_id>\n");
        return 2;
    };
    const body = std.json.Stringify.valueAlloc(gpa, protocol.vault.CreateGrantRequest{
        .session_id = sid,
        .ttl_seconds = opt.ttl_seconds,
        .frozen = opt.frozen,
        .label = opt.label,
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(body);

    var resp = http.requestJson(gpa, io, endpoint, "POST", "/vault/grants", body) catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    if (json or (resp.status != 200 and resp.status != 201)) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200 or resp.status == 201) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.vault.CreateGrantResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    var buf: [320]u8 = undefined;
    const line = std.mem.print(&buf, "grant={s}\tsession={s}\ttoken={s}\texpires={d}\tmode={s}\n", .{
        parsed.value.grant.id,
        parsed.value.grant.session_id,
        parsed.value.token,
        parsed.value.grant.expires_ts,
        if (parsed.value.grant.max_seq != null) "frozen" else "live",
    }) catch "grant created\n";
    render.writeStdout(io, line);
    return 0;
}

fn runGrantsList(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, json: bool) u8 {
    var resp = http.requestJson(gpa, io, endpoint, "GET", "/vault/grants", null) catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    if (json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const parsed = std.json.parseFromSlice(protocol.vault.GrantsListResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    if (parsed.value.grants.len == 0) {
        render.writeStdout(io, "no active share grants\n");
        return 0;
    }
    var buf: [256]u8 = undefined;
    for (parsed.value.grants) |g| {
        const line = std.mem.print(&buf, "{s}\tsession={s}\texpires={d}\tmode={s}\tlabel={s}\n", .{
            g.id,
            g.session_id,
            g.expires_ts,
            if (g.max_seq != null) "frozen" else "live",
            if (g.label.len > 0) g.label else "-",
        }) catch continue;
        render.writeStdout(io, line);
    }
    return 0;
}

fn runRevoke(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, json: bool, opt: VaultOptions) u8 {
    const gid = opt.grant_id orelse {
        render.writeStderr(io, "tau vault revoke: missing <grant_id>\n");
        return 2;
    };
    const path = gpa.print("/vault/grants/{s}", .{gid}) catch return 1;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, endpoint, "DELETE", path, null) catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    if (json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    render.writeStdout(io, "grant revoked\n");
    return 0;
}

fn resolvePassphrase(
    gpa: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    flag_pw: ?[]const u8,
    prompt: []const u8,
    owned_out: *?[]u8,
) ?[]const u8 {
    if (flag_pw) |p| {
        if (p.len > 0) return p;
    }
    if (environ_map.get("TAU_VAULT_PASSPHRASE")) |env_pw| {
        if (env_pw.len > 0) return env_pw;
    }
    const stdin_file = std.Io.File.stdin();
    const is_tty = stdin_file.isTty(io) catch false;
    if (is_tty) render.writeStderr(io, prompt);

    var saved_termios: ?std.posix.termios = null;
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        if (is_tty) {
            if (std.posix.tcgetattr(0)) |orig| {
                saved_termios = orig;
                var noecho = orig;
                noecho.lflag.ECHO = false;
                std.posix.tcsetattr(0, .NOW, noecho) catch |err| log.debug("tcsetattr noecho failed: {t}", .{err});
            } else |err| {
                log.debug("tcgetattr failed: {t}", .{err});
            }
        }
    }
    defer {
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            if (saved_termios) |orig| {
                std.posix.tcsetattr(0, .NOW, orig) catch |err| log.debug("tcsetattr restore failed: {t}", .{err});
            }
        }
        if (is_tty) render.writeStderr(io, "\n");
    }

    var rbuf: [256]u8 = undefined;
    var sr = stdin_file.reader(io, &rbuf);
    const raw = sr.interface.takeDelimiterExclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return null,
        else => return null,
    };
    const trimmed = std.mem.trim(u8, raw, "\r\n");
    if (trimmed.len == 0) return null;
    const copy = gpa.dupe(u8, trimmed) catch return null;
    owned_out.* = copy;
    return copy;
}

fn readOsKeyringKek(gpa: Allocator, io: std.Io) ?[]u8 {
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .linux => &.{ "secret-tool", "lookup", "service", "tau-vault", "account", "master" },
        .macos => &.{ "security", "find-generic-password", "-s", "tau-vault", "-a", "master", "-w" },
        else => return null,
    };
    const res = std.process.run(gpa, io, .{ .argv = argv }) catch return null;
    defer gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        std.crypto.secureZero(u8, res.stdout);
        gpa.free(res.stdout);
        return null;
    }
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    const out = gpa.dupe(u8, trimmed) catch {
        std.crypto.secureZero(u8, res.stdout);
        gpa.free(res.stdout);
        return null;
    };
    std.crypto.secureZero(u8, res.stdout);
    gpa.free(res.stdout);
    if (out.len == 0) {
        gpa.free(out);
        return null;
    }
    return out;
}

fn storeOsKeyringKek(io: std.Io, kek_b64: []const u8) bool {
    if (comptime builtin.os.tag == .linux) {
        var child = std.process.spawn(io, .{
            .argv = &.{ "secret-tool", "store", "--label=tau session vault", "service", "tau-vault", "account", "master" },
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return false;
        if (child.stdin) |stdin_file| {
            stdin_file.writeStreamingAll(io, kek_b64) catch {
                stdin_file.close(io);
                _ = child.wait(io) catch return false;
                return false;
            };
            stdin_file.close(io);
            child.stdin = null;
        }
        const term = child.wait(io) catch return false;
        return switch (term) {
            .exited => |c| c == 0,
            else => false,
        };
    } else if (comptime builtin.os.tag == .macos) {
        var child = std.process.spawn(io, .{
            .argv = &.{ "security", "add-generic-password", "-U", "-s", "tau-vault", "-a", "master", "-w", kek_b64 },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return false;
        const term = child.wait(io) catch return false;
        return switch (term) {
            .exited => |c| c == 0,
            else => false,
        };
    }
    return false;
}

fn runOrphans(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, json: bool, opt: VaultOptions) u8 {
    if (opt.delete_orphan) |sid| {
        if (!opt.confirm_yes) {
            render.writeStderr(io, "tau vault orphans: pass --yes to confirm deletion of orphan artifact directory\n");
            return 2;
        }
        const path = gpa.print("/vault/orphan-artifacts/{s}", .{sid}) catch return 1;
        defer gpa.free(path);
        var resp = http.requestJson(gpa, io, endpoint, "DELETE", path, null) catch |err| return reportErr(io, err);
        defer resp.deinit(gpa);
        if (json or resp.status != 200) {
            render.writeStdout(io, resp.body);
            render.writeStdout(io, "\n");
            return if (resp.status == 200) 0 else 1;
        }
        render.writeStdout(io, "orphan artifact directory deleted\n");
        return 0;
    }

    var resp = http.requestJson(gpa, io, endpoint, "GET", "/vault/orphan-artifacts", null) catch |err| return reportErr(io, err);
    defer resp.deinit(gpa);
    if (json or resp.status != 200) {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return if (resp.status == 200) 0 else 1;
    }
    const OrphanResp = struct { orphans: []const []const u8 = &.{} };
    const parsed = std.json.parseFromSlice(OrphanResp, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStdout(io, resp.body);
        render.writeStdout(io, "\n");
        return 0;
    };
    defer parsed.deinit();
    if (parsed.value.orphans.len == 0) {
        render.writeStdout(io, "no orphan artifact directories\n");
        return 0;
    }
    for (parsed.value.orphans) |oid| {
        render.writeStdout(io, oid);
        render.writeStdout(io, ".artifacts\n");
    }
    return 0;
}
