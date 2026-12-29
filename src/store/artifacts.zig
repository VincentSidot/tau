//! Vault-aware & RAM-backed per-session image artifact storage (`#53`).
//!
//! Routes all `<sid>.artifacts/` reads, writes, listings, deletion, and migration
//! through `Store` with the same three privacy modes as session media (`#31`/`#32`):
//! - **Encrypted session** (`.refs.json.enc`): AEAD-encrypted `<rel>.enc` under `DEK_session` (0700/0600, 423 when locked).
//! - **Private session** (`p-*`): strictly in RAM inside `MemStore` with bounded quota (zero disk I/O).
//! - **Plain session**: atomic writes on disk with 0700/0600 permissions.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const store = @import("root.zig");
const store_io = @import("io.zig");
const vault_mod = @import("vault.zig");
const vault_io = @import("vault_io.zig");

const log = std.log.scoped(.store);
const Allocator = std.mem.Allocator;

/// Maximum raw artifact file size (32 MiB).
pub const max_artifact_bytes: usize = 32 << 20;

const artifact_subdirs = [_][]const u8{ "refs", "iters", "crops", "audits" };
const artifact_root_files = [_][]const u8{ "base.png", "final.png", "plan.json", "left_defects.json" };

/// Arena-owned list of orphan `<sid>` artifact directory IDs.
pub const OwnedOrphans = struct {
    arena: std.heap.ArenaAllocator,
    ids: [][]const u8,

    /// Releases arena storage.
    pub fn deinit(self: *OwnedOrphans) void {
        self.arena.deinit();
    }
};

/// Validates a path token (no traversal, ASCII alphanumeric/`-`/`_`/`.`).
pub fn isSafeToken(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.';
        if (!ok) return false;
    }
    return std.mem.find(u8, s, "..") == null;
}

/// Validates that `rel` is strictly one of `base.png`, `final.png`, `plan.json`,
/// `left_defects.json`, or `{refs,iters,crops,audits}/<safe_name>`.
pub fn isSafeRelArtifactPath(rel: []const u8) bool {
    for (artifact_root_files) |rf| {
        if (std.mem.eql(u8, rel, rf)) return true;
    }
    const slash = std.mem.findScalar(u8, rel, '/') orelse return false;
    const sub = rel[0..slash];
    const file = rel[slash + 1 ..];
    if (std.mem.findScalar(u8, file, '/') != null) return false;
    var sub_ok = false;
    for (artifact_subdirs) |sd| {
        if (std.mem.eql(u8, sub, sd)) {
            sub_ok = true;
            break;
        }
    }
    return sub_ok and isSafeToken(file);
}

/// Writes artifact `rel` for `sid` (encrypted under DEK, RAM for `--private`, or plain 0600).
pub fn writeArtifact(st: *store.Store, sid: []const u8, rel: []const u8, bytes: []const u8) store.Error!void {
    try store_io.validateSessionId(sid);
    if (!isSafeRelArtifactPath(rel)) return error.InvalidSessionId;
    if (bytes.len > max_artifact_bytes) return error.ArtifactQuotaExceeded;

    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);

    if (protocol.isPrivateSessionId(sid)) {
        return st.mem.putArtifact(st.gpa, sid, rel, bytes);
    }
    const mode = try resolveDiskModeLocked(st, sid, true);
    try writeDiskArtifactLocked(st, sid, mode, rel, bytes);
}

/// Atomically allocates the next sequential `ref_rNN.png` for `sid` and writes `bytes`
/// under a single `Store.mu` lock so a concurrent delete leaves nothing behind (`#67`).
pub fn uploadNextRef(st: *store.Store, sid: []const u8, bytes: []const u8) store.Error!u32 {
    try store_io.validateSessionId(sid);
    if (bytes.len > max_artifact_bytes) return error.ArtifactQuotaExceeded;

    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);

    if (protocol.isPrivateSessionId(sid)) {
        if (!st.mem.hasSession(sid)) return error.SessionNotFound;
        const next_n = try nextRefNumberLocked(st, sid);
        var rel_buf: [64]u8 = undefined;
        const rel = std.mem.print(&rel_buf, "refs/ref_r{d:0>2}.png", .{next_n}) catch return error.InvalidSessionId;
        try st.mem.putArtifact(st.gpa, sid, rel, bytes);
        return next_n;
    }
    const mode = try resolveDiskModeLocked(st, sid, true);
    const next_n = try nextRefNumberLocked(st, sid);
    var rel_buf: [64]u8 = undefined;
    const rel = std.mem.print(&rel_buf, "refs/ref_r{d:0>2}.png", .{next_n}) catch return error.InvalidSessionId;
    try writeDiskArtifactLocked(st, sid, mode, rel, bytes);
    return next_n;
}

fn writeDiskArtifactLocked(st: *store.Store, sid: []const u8, mode: DiskMode, rel: []const u8, bytes: []const u8) store.Error!void {
    const root = st.gpa.print("{s}/{s}.artifacts", .{ st.dir_path, sid }) catch return error.OutOfMemory;
    defer st.gpa.free(root);
    try ensureArtifactDirs0700(st.gpa, st.io, root, rel);

    const plain_path = st.gpa.print("{s}/{s}", .{ root, rel }) catch return error.OutOfMemory;
    defer st.gpa.free(plain_path);

    switch (mode) {
        .encrypted => {
            const dek = try vault_io.resolveSessionDek(&st.vault, st.gpa, st.io, st.dir_path, sid);
            const enc_path = st.gpa.print("{s}.enc", .{plain_path}) catch return error.OutOfMemory;
            defer st.gpa.free(enc_path);
            var aad_buf: [320]u8 = undefined;
            const aad = std.mem.print(&aad_buf, "tau-artifact-v1:{s}:{s}", .{ sid, rel }) catch return error.InvalidSessionId;
            const sealed = vault_mod.sealBlob(st.gpa, st.io, dek, aad, bytes) catch return error.OutOfMemory;
            defer st.gpa.free(sealed);
            try writeFileAtomic0600(st.gpa, st.io, enc_path, sealed);
            // Remove any legacy cleartext copy if present.
            std.Io.Dir.cwd().deleteFile(st.io, plain_path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => log.debug("artifact cleartext cleanup skipped: {t}", .{err}),
            };
        },
        .plain => try writeFileAtomic0600(st.gpa, st.io, plain_path, bytes),
    }
}

/// Reads artifact `rel` for `sid` (decrypting if encrypted, from RAM if `--private`, or plain).
pub fn readArtifact(st: *store.Store, gpa: Allocator, sid: []const u8, rel: []const u8) store.Error![]u8 {
    try store_io.validateSessionId(sid);
    if (!isSafeRelArtifactPath(rel)) return error.InvalidSessionId;

    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);
    return readArtifactLocked(st, gpa, sid, rel);
}

fn readArtifactLocked(st: *store.Store, gpa: Allocator, sid: []const u8, rel: []const u8) store.Error![]u8 {
    if (protocol.isPrivateSessionId(sid)) {
        return st.mem.getArtifactAlloc(gpa, sid, rel);
    }
    const mode = try resolveDiskModeLocked(st, sid, false);
    const plain_path = gpa.print("{s}/{s}.artifacts/{s}", .{ st.dir_path, sid, rel }) catch return error.OutOfMemory;
    defer gpa.free(plain_path);

    switch (mode) {
        .encrypted => {
            const dek = try vault_io.resolveSessionDek(&st.vault, gpa, st.io, st.dir_path, sid);
            const enc_path = gpa.print("{s}.enc", .{plain_path}) catch return error.OutOfMemory;
            defer gpa.free(enc_path);
            if (std.Io.Dir.cwd().readFileAlloc(st.io, enc_path, gpa, .limited(max_artifact_bytes + 1024))) |sealed| {
                defer gpa.free(sealed);
                var aad_buf: [320]u8 = undefined;
                const aad = std.mem.print(&aad_buf, "tau-artifact-v1:{s}:{s}", .{ sid, rel }) catch return error.InvalidSessionId;
                return vault_mod.openBlob(gpa, dek, aad, sealed);
            } else |err| switch (err) {
                error.FileNotFound => {
                    // Pre-migration cleartext fallback (only reachable while vault is unlocked).
                    return std.Io.Dir.cwd().readFileAlloc(st.io, plain_path, gpa, .limited(max_artifact_bytes)) catch |perr| switch (perr) {
                        error.FileNotFound => return error.NodeNotFound,
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.IoFailed,
                    };
                },
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.IoFailed,
            }
        },
        .plain => {
            return std.Io.Dir.cwd().readFileAlloc(st.io, plain_path, gpa, .limited(max_artifact_bytes)) catch |err| switch (err) {
                error.FileNotFound => return error.NodeNotFound,
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.IoFailed,
            };
        },
    }
}

/// Computes the next sequential `ref_rNN` number for `sid` across RAM, encrypted, or plain storage.
pub fn nextRefNumber(st: *store.Store, sid: []const u8) store.Error!u32 {
    try store_io.validateSessionId(sid);
    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);

    if (protocol.isPrivateSessionId(sid)) {
        if (!st.mem.hasSession(sid)) return error.SessionNotFound;
    } else {
        _ = try resolveDiskModeLocked(st, sid, false);
    }
    return nextRefNumberLocked(st, sid);
}

fn nextRefNumberLocked(st: *store.Store, sid: []const u8) store.Error!u32 {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| st.gpa.free(n);
        names.deinit(st.gpa);
    }
    try listSubdirLogicalNamesLocked(st, st.gpa, sid, "refs", ".png", &names);

    var max_n: u32 = 0;
    for (names.items) |name| {
        if (std.mem.startsWith(u8, name, "ref_r") and std.mem.endsWith(u8, name, ".png")) {
            const digits = name["ref_r".len .. name.len - ".png".len];
            if (std.fmt.parseInt(u32, digits, 10) catch null) |n| {
                if (n > max_n) max_n = n;
            }
        }
    }
    return max_n + 1;
}

/// Renders the full JSON manifest for `GET /sessions/:id/artifacts`, enforcing session
/// existence (`404`) and vault lock (`423`) (`#53`, `#67`).
pub fn listArtifactsJson(st: *store.Store, gpa: Allocator, sid: []const u8) store.Error![]u8 {
    try store_io.validateSessionId(sid);
    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);

    if (protocol.isPrivateSessionId(sid)) {
        if (!st.mem.hasSession(sid)) return error.SessionNotFound;
    } else {
        const mode = try resolveDiskModeLocked(st, sid, false);
        if (mode == .encrypted and !st.vault.unlocked) return error.VaultLocked;
    }

    const has_base = try hasArtifactLocked(st, sid, "base.png");
    const has_final = try hasArtifactLocked(st, sid, "final.png");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    out.print(gpa, "{{\"base\":{},\"final\":{},\"refs\":[", .{ has_base, has_final }) catch return error.OutOfMemory;
    try appendSubdirPngListLocked(st, gpa, &out, sid, "refs", false);
    out.appendSlice(gpa, "],\"iters\":[") catch return error.OutOfMemory;
    try appendSubdirPngListLocked(st, gpa, &out, sid, "iters", true);
    out.appendSlice(gpa, "],\"crops\":[") catch return error.OutOfMemory;
    try appendSubdirPngListLocked(st, gpa, &out, sid, "crops", false);
    out.appendSlice(gpa, "],\"plan\":") catch return error.OutOfMemory;
    try appendOptionalJsonLocked(st, gpa, &out, sid, "plan.json", "null");
    out.appendSlice(gpa, ",\"left_defects\":") catch return error.OutOfMemory;
    try appendOptionalJsonLocked(st, gpa, &out, sid, "left_defects.json", "{\"v\":1,\"ids\":[]}");
    out.appendSlice(gpa, ",\"versions\":[") catch return error.OutOfMemory;
    try appendSubdirJsonListLocked(st, gpa, &out, sid, "iters");
    out.appendSlice(gpa, "],\"audits\":[") catch return error.OutOfMemory;
    try appendSubdirJsonListLocked(st, gpa, &out, sid, "audits");
    out.appendSlice(gpa, "]}\n") catch return error.OutOfMemory;
    return out.toOwnedSlice(gpa) catch return error.OutOfMemory;
}

/// Returns `<dir_path>/<sid>.artifacts` path (caller owns memory).
pub fn artifactsDirPathAlloc(gpa: Allocator, dir_path: []const u8, sid: []const u8) store.Error![]u8 {
    return gpa.print("{s}/{s}.artifacts", .{ dir_path, sid }) catch return error.OutOfMemory;
}

/// Returns `true` when `sid` has any stored artifact or uploaded reference image (plain, encrypted, or RAM, `#104`).
pub fn hasAnyArtifact(st: *store.Store, sid: []const u8) bool {
    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);
    if (protocol.isPrivateSessionId(sid)) return st.mem.hasAnyArtifact(sid);
    const root = st.gpa.print("{s}/{s}.artifacts", .{ st.dir_path, sid }) catch return false;
    defer st.gpa.free(root);
    var dir = std.Io.Dir.cwd().openDir(st.io, root, .{ .iterate = true }) catch return false;
    defer dir.close(st.io);
    var it = dir.iterate();
    while (it.next(st.io) catch null) |entry| {
        if (entry.kind == .file and !std.mem.endsWith(u8, entry.name, ".tmp")) return true;
        if (entry.kind == .directory) {
            const sub_path = st.gpa.print("{s}/{s}", .{ root, entry.name }) catch continue;
            defer st.gpa.free(sub_path);
            var sdir = std.Io.Dir.cwd().openDir(st.io, sub_path, .{ .iterate = true }) catch continue;
            defer sdir.close(st.io);
            var sit = sdir.iterate();
            while (sit.next(st.io) catch null) |se| {
                if (se.kind == .file and !std.mem.endsWith(u8, se.name, ".tmp")) return true;
            }
        }
    }
    return false;
}

/// Best-effort recursive removal of `adir` (`<dir_path>/<sid>.artifacts`).
pub fn deleteArtifactsDirPath(st: *store.Store, sid: []const u8, adir: []const u8) void {
    std.Io.Dir.cwd().deleteTree(st.io, adir) catch |err| {
        log.debug("artifact dir cleanup skipped for {s}: {t}", .{ sid, err });
    };
}

/// Atomically encrypts any cleartext artifact files under `<sid>.artifacts/` for an encrypted
/// session `sid`. Safe and idempotent if interrupted mid-way and re-run (`#53`).
/// Caller MUST hold `st.mu`.
pub fn migrateSessionArtifactsLocked(st: *store.Store, sid: []const u8) store.Error!u32 {
    const dek = try vault_io.resolveSessionDek(&st.vault, st.gpa, st.io, st.dir_path, sid);
    const root = st.gpa.print("{s}/{s}.artifacts", .{ st.dir_path, sid }) catch return error.OutOfMemory;
    defer st.gpa.free(root);

    var root_dir = std.Io.Dir.cwd().openDir(st.io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return error.IoFailed,
    };
    root_dir.close(st.io);
    chmodPath0700(root);

    var migrated: u32 = 0;
    for (artifact_root_files) |rf| {
        if (try migrateOneArtifactFileLocked(st, sid, root, rf, dek)) migrated += 1;
    }
    for (artifact_subdirs) |sd| {
        const sub_path = st.gpa.print("{s}/{s}", .{ root, sd }) catch return error.OutOfMemory;
        defer st.gpa.free(sub_path);
        var sdir = std.Io.Dir.cwd().openDir(st.io, sub_path, .{ .iterate = true }) catch continue;
        defer sdir.close(st.io);
        chmodPath0700(sub_path);

        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| st.gpa.free(n);
            names.deinit(st.gpa);
        }
        var it = sdir.iterate();
        while (it.next(st.io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (std.mem.endsWith(u8, entry.name, ".tmp")) {
                const stale = st.gpa.print("{s}/{s}", .{ sub_path, entry.name }) catch continue;
                defer st.gpa.free(stale);
                std.Io.Dir.cwd().deleteFile(st.io, stale) catch |err| log.debug("stale tmp cleanup skipped: {t}", .{err});
                continue;
            }
            if (std.mem.endsWith(u8, entry.name, ".enc")) continue;
            if (!isSafeToken(entry.name)) continue;
            const dup = st.gpa.dupe(u8, entry.name) catch return error.OutOfMemory;
            names.append(st.gpa, dup) catch {
                st.gpa.free(dup);
                return error.OutOfMemory;
            };
        }
        for (names.items) |fname| {
            const rel = st.gpa.print("{s}/{s}", .{ sd, fname }) catch return error.OutOfMemory;
            defer st.gpa.free(rel);
            if (try migrateOneArtifactFileLocked(st, sid, root, rel, dek)) migrated += 1;
        }
    }
    return migrated;
}

fn migrateOneArtifactFileLocked(
    st: *store.Store,
    sid: []const u8,
    root: []const u8,
    rel: []const u8,
    dek: [vault_mod.key_len]u8,
) store.Error!bool {
    const plain_path = st.gpa.print("{s}/{s}", .{ root, rel }) catch return error.OutOfMemory;
    defer st.gpa.free(plain_path);
    const enc_path = st.gpa.print("{s}.enc", .{plain_path}) catch return error.OutOfMemory;
    defer st.gpa.free(enc_path);

    // Clean up any leftover interrupted `.tmp`.
    const stale_tmp = st.gpa.print("{s}.tmp", .{enc_path}) catch return error.OutOfMemory;
    defer st.gpa.free(stale_tmp);
    std.Io.Dir.cwd().deleteFile(st.io, stale_tmp) catch |err| switch (err) {
        error.FileNotFound => {},
        else => log.debug("artifact stale tmp cleanup skipped: {t}", .{err}),
    };

    const raw = std.Io.Dir.cwd().readFileAlloc(st.io, plain_path, st.gpa, .limited(max_artifact_bytes)) catch |err| switch (err) {
        error.FileNotFound => return false,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer st.gpa.free(raw);

    var aad_buf: [320]u8 = undefined;
    const aad = std.mem.print(&aad_buf, "tau-artifact-v1:{s}:{s}", .{ sid, rel }) catch return error.InvalidSessionId;
    const sealed = vault_mod.sealBlob(st.gpa, st.io, dek, aad, raw) catch return error.OutOfMemory;
    defer st.gpa.free(sealed);

    try writeFileAtomic0600(st.gpa, st.io, enc_path, sealed);

    // Verify encrypted artifact decrypts cleanly before deleting cleartext original.
    const verify_raw = std.Io.Dir.cwd().readFileAlloc(st.io, enc_path, st.gpa, .limited(max_artifact_bytes + 1024)) catch return error.IoFailed;
    defer st.gpa.free(verify_raw);
    const opened = try vault_mod.openBlob(st.gpa, dek, aad, verify_raw);
    defer st.gpa.free(opened);
    if (!std.mem.eql(u8, opened, raw)) return error.CorruptSession;

    std.Io.Dir.cwd().deleteFile(st.io, plain_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return error.IoFailed,
    };
    return true;
}

/// Lists all `<sid>.artifacts` directories in `st.dir_path` that have no matching session
/// refs file (`.refs.json` or `.refs.json.enc`). Never deletes anything (`#53`).
pub fn listOrphanArtifacts(st: *store.Store, gpa: Allocator) store.Error!OwnedOrphans {
    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var dir = std.Io.Dir.cwd().openDir(st.io, st.dir_path, .{ .iterate = true }) catch return error.IoFailed;
    defer dir.close(st.io);

    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(a);

    var it = dir.iterate();
    while (it.next(st.io) catch return error.IoFailed) |entry| {
        if (entry.kind != .directory) continue;
        if (!std.mem.endsWith(u8, entry.name, ".artifacts")) continue;
        const sid = entry.name[0 .. entry.name.len - ".artifacts".len];
        if (!isSafeToken(sid)) continue;
        if (try sessionRefsExistLocked(st, sid)) continue;
        list.append(a, a.dupe(u8, sid) catch return error.OutOfMemory) catch return error.OutOfMemory;
    }
    const slice = list.toOwnedSlice(a) catch return error.OutOfMemory;
    std.mem.sort([]const u8, slice, {}, struct {
        fn lessThan(_: void, l: []const u8, r: []const u8) bool {
            return std.mem.order(u8, l, r) == .lt;
        }
    }.lessThan);
    return .{ .arena = arena, .ids = slice };
}

/// Deletes an explicitly confirmed orphan `<sid>.artifacts` directory.
/// Refuses to delete if a live session refs file exists for `sid` (`#53`).
pub fn deleteOrphanArtifact(st: *store.Store, sid: []const u8) store.Error!bool {
    try store_io.validateSessionId(sid);
    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);

    if (try sessionRefsExistLocked(st, sid)) return false;
    const adir = st.gpa.print("{s}/{s}.artifacts", .{ st.dir_path, sid }) catch return error.OutOfMemory;
    defer st.gpa.free(adir);
    var d = std.Io.Dir.cwd().openDir(st.io, adir, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return error.IoFailed,
    };
    d.close(st.io);
    std.Io.Dir.cwd().deleteTree(st.io, adir) catch return error.IoFailed;
    return true;
}

const DiskMode = enum { encrypted, plain };

/// Proves the on-disk storage mode for `sid` under `st.mu` (`#67`).
/// - Unknown or deleted sessions ALWAYS return `error.SessionNotFound` (`404`).
/// - With a vault initialized, writes NEVER fall back to cleartext: locked vault
///   refuses with `error.VaultLocked` (`423`), and pre-vault cleartext sessions
///   stay readable and are transparently encrypted on their next write.
fn resolveDiskModeLocked(st: *store.Store, sid: []const u8, for_write: bool) store.Error!DiskMode {
    if (try vault_io.isEncryptedSession(st.gpa, st.io, st.dir_path, sid)) {
        if (!st.vault.unlocked) return error.VaultLocked;
        return .encrypted;
    }
    const plain_refs = store_io.refsPath(st.gpa, st.dir_path, sid) catch return error.OutOfMemory;
    defer st.gpa.free(plain_refs);
    if (std.Io.Dir.cwd().openFile(st.io, plain_refs, .{ .mode = .read_only })) |f| {
        f.close(st.io);
        if (for_write and st.vault.initialized) {
            if (!st.vault.unlocked) return error.VaultLocked;
            try vault_io.migrateOneSessionLocked(st, sid);
            return .encrypted;
        }
        return .plain;
    } else |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        else => return error.IoFailed,
    }
}

fn sessionRefsExistLocked(st: *store.Store, sid: []const u8) store.Error!bool {
    if (try vault_io.isEncryptedSession(st.gpa, st.io, st.dir_path, sid)) return true;
    const plain_refs = store_io.refsPath(st.gpa, st.dir_path, sid) catch return error.OutOfMemory;
    defer st.gpa.free(plain_refs);
    if (std.Io.Dir.cwd().openFile(st.io, plain_refs, .{ .mode = .read_only })) |f| {
        f.close(st.io);
        return true;
    } else |_| return false;
}

fn hasArtifactLocked(st: *store.Store, sid: []const u8, rel: []const u8) store.Error!bool {
    if (protocol.isPrivateSessionId(sid)) {
        return st.mem.hasArtifact(sid, rel) catch |err| switch (err) {
            error.SessionNotFound => false,
            else => return err,
        };
    }
    const base = st.gpa.print("{s}/{s}.artifacts/{s}", .{ st.dir_path, sid, rel }) catch return error.OutOfMemory;
    defer st.gpa.free(base);
    if (std.Io.Dir.cwd().openFile(st.io, base, .{ .mode = .read_only })) |f| {
        f.close(st.io);
        return true;
    } else |err| log.debug("plain artifact probe skipped for {s}: {t}", .{ rel, err });
    const enc = st.gpa.print("{s}.enc", .{base}) catch return error.OutOfMemory;
    defer st.gpa.free(enc);
    if (std.Io.Dir.cwd().openFile(st.io, enc, .{ .mode = .read_only })) |f| {
        f.close(st.io);
        return true;
    } else |_| return false;
}

fn listSubdirLogicalNamesLocked(
    st: *store.Store,
    gpa: Allocator,
    sid: []const u8,
    sub: []const u8,
    ext: []const u8,
    out: *std.ArrayList([]u8),
) store.Error!void {
    if (protocol.isPrivateSessionId(sid)) {
        const prefix = gpa.print("{s}/", .{sub}) catch return error.OutOfMemory;
        defer gpa.free(prefix);
        st.mem.listArtifactNamesAlloc(gpa, sid, prefix, ext, out) catch |err| switch (err) {
            error.SessionNotFound => return,
            else => return err,
        };
        return;
    }
    const dir_path = gpa.print("{s}/{s}.artifacts/{s}", .{ st.dir_path, sid, sub }) catch return error.OutOfMemory;
    defer gpa.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(st.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(st.io);

    var it = dir.iterate();
    while (it.next(st.io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const logical = if (std.mem.endsWith(u8, entry.name, ".enc"))
            entry.name[0 .. entry.name.len - ".enc".len]
        else
            entry.name;
        if (!std.mem.endsWith(u8, logical, ext)) continue;
        var dup_exists = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, logical)) {
                dup_exists = true;
                break;
            }
        }
        if (dup_exists) continue;
        const copy = gpa.dupe(u8, logical) catch return error.OutOfMemory;
        out.append(gpa, copy) catch {
            gpa.free(copy);
            return error.OutOfMemory;
        };
    }
    std.mem.sort([]u8, out.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
}

fn appendSubdirPngListLocked(
    st: *store.Store,
    gpa: Allocator,
    out: *std.ArrayList(u8),
    sid: []const u8,
    sub: []const u8,
    as_iter_objects: bool,
) store.Error!void {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    try listSubdirLogicalNamesLocked(st, gpa, sid, sub, ".png", &names);
    for (names.items, 0..) |name, idx| {
        if (idx > 0) out.append(gpa, ',') catch return error.OutOfMemory;
        if (as_iter_objects) {
            out.print(gpa, "{{\"n\":{d},\"file\":\"{s}\"}}", .{ idx + 1, name }) catch return error.OutOfMemory;
        } else {
            out.print(gpa, "\"{s}\"", .{name}) catch return error.OutOfMemory;
        }
    }
}

fn appendOptionalJsonLocked(
    st: *store.Store,
    gpa: Allocator,
    out: *std.ArrayList(u8),
    sid: []const u8,
    rel: []const u8,
    fallback: []const u8,
) store.Error!void {
    const bytes = readArtifactLocked(st, gpa, sid, rel) catch |err| switch (err) {
        error.NodeNotFound, error.SessionNotFound => {
            out.appendSlice(gpa, fallback) catch return error.OutOfMemory;
            return;
        },
        else => return err,
    };
    defer gpa.free(bytes);
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len > 0 and (trimmed[0] == '{' or trimmed[0] == '[')) {
        out.appendSlice(gpa, trimmed) catch return error.OutOfMemory;
    } else {
        out.appendSlice(gpa, fallback) catch return error.OutOfMemory;
    }
}

fn appendSubdirJsonListLocked(
    st: *store.Store,
    gpa: Allocator,
    out: *std.ArrayList(u8),
    sid: []const u8,
    sub: []const u8,
) store.Error!void {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    try listSubdirLogicalNamesLocked(st, gpa, sid, sub, ".json", &names);
    var wrote: usize = 0;
    for (names.items) |name| {
        const rel = gpa.print("{s}/{s}", .{ sub, name }) catch return error.OutOfMemory;
        defer gpa.free(rel);
        const bytes = readArtifactLocked(st, gpa, sid, rel) catch continue;
        defer gpa.free(bytes);
        const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
        if (trimmed.len == 0 or trimmed[0] != '{') continue;
        if (wrote > 0) out.append(gpa, ',') catch return error.OutOfMemory;
        out.appendSlice(gpa, trimmed) catch return error.OutOfMemory;
        wrote += 1;
    }
}

fn ensureArtifactDirs0700(gpa: Allocator, io: std.Io, root: []const u8, rel: []const u8) store.Error!void {
    std.Io.Dir.cwd().createDirPath(io, root) catch return error.IoFailed;
    chmodPath0700(root);
    if (std.mem.findScalar(u8, rel, '/')) |slash| {
        const sub = gpa.print("{s}/{s}", .{ root, rel[0..slash] }) catch return error.OutOfMemory;
        defer gpa.free(sub);
        std.Io.Dir.cwd().createDirPath(io, sub) catch return error.IoFailed;
        chmodPath0700(sub);
    }
}

fn writeFileAtomic0600(gpa: Allocator, io: std.Io, path: []const u8, bytes: []const u8) store.Error!void {
    const tmp = gpa.print("{s}.tmp", .{path}) catch return error.OutOfMemory;
    defer gpa.free(tmp);
    const f = std.Io.Dir.cwd().createFile(io, tmp, .{ .truncate = true, .permissions = .fromMode(0o600) }) catch return error.IoFailed;
    f.writeStreamingAll(io, bytes) catch {
        f.close(io);
        return error.IoFailed;
    };
    f.close(io);
    std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, io) catch return error.IoFailed;
    chmodPathMode(path, 0o600);
}

fn chmodPath0700(path: []const u8) void {
    chmodPathMode(path, 0o700);
}

fn chmodPathMode(path: []const u8, mode: u32) void {
    if (comptime builtin.os.tag == .linux) {
        if (path.len < 511) {
            var zbuf: [512]u8 = undefined;
            @memcpy(zbuf[0..path.len], path);
            zbuf[path.len] = 0;
            const zptr: [*:0]const u8 = @ptrCast(zbuf[0..path.len]);
            _ = std.os.linux.chmod(zptr, mode);
        }
    }
}

test "artifacts #53: encrypted, private, plain modes, vault lock 423, migration & orphan listing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const png_sig = "\x89PNG\r\n\x1a\nFAKE_PNG_DATA";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(tmp_path);

    var st = try store.Store.init(gpa, io, tmp_path);
    defer st.deinit();

    // 1. Plain session before vault init: write/read/list/delete + mode 0600/0700.
    const plain_sid = try st.createSession(tmp_path, "mock", "sys");
    defer gpa.free(plain_sid);
    try writeArtifact(&st, plain_sid, "base.png", png_sig);
    try writeArtifact(&st, plain_sid, "iters/iter_01.png", png_sig);
    try writeArtifact(&st, plain_sid, "iters/iter_01.json", "{\"n\":1,\"status\":\"kept\"}");
    {
        const got = try readArtifact(&st, gpa, plain_sid, "iters/iter_01.png");
        defer gpa.free(got);
        try std.testing.expectEqualStrings(png_sig, got);
        const manifest = try listArtifactsJson(&st, gpa, plain_sid);
        defer gpa.free(manifest);
        try std.testing.expect(std.mem.find(u8, manifest, "\"base\":true") != null);
        try std.testing.expect(std.mem.find(u8, manifest, "\"iter_01.png\"") != null);
        try std.testing.expect(std.mem.find(u8, manifest, "\"status\":\"kept\"") != null);
    }

    // 2. Private session (`p-*`): strictly in RAM, zero disk dir created, cleaned on delete.
    const priv_sid = try st.createSessionOpts(tmp_path, "mock", "sys", &.{}, true);
    defer gpa.free(priv_sid);
    try writeArtifact(&st, priv_sid, "base.png", png_sig);
    try writeArtifact(&st, priv_sid, "refs/ref_r01.png", png_sig);
    try std.testing.expectEqual(@as(u32, 2), try nextRefNumber(&st, priv_sid));
    {
        const got = try readArtifact(&st, gpa, priv_sid, "base.png");
        defer gpa.free(got);
        try std.testing.expectEqualStrings(png_sig, got);
        const priv_disk = try gpa.print("{s}/{s}.artifacts", .{ tmp_path, priv_sid });
        defer gpa.free(priv_disk);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(io, priv_disk, .{}));
    }
    try st.deleteSession(priv_sid);
    try std.testing.expectError(error.SessionNotFound, readArtifact(&st, gpa, priv_sid, "base.png"));

    // 3. Initialize vault -> migrate plain_sid (including its artifacts) & verify no PNG signature on disk.
    try st.vaultInit("test-passphrase-53", "unit", .{ .t = 1, .m = 64, .p = 1 });
    const mig = try st.vaultMigrate();
    try std.testing.expectEqual(@as(u32, 1), mig.migrated);

    // Simulate an interrupted migration (stale .tmp + leftover cleartext) and re-run vaultMigrate!
    const leftover = try gpa.print("{s}/{s}.artifacts/final.png", .{ tmp_path, plain_sid });
    defer gpa.free(leftover);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = leftover, .data = png_sig });
    const stale_tmp = try gpa.print("{s}/{s}.artifacts/final.png.enc.tmp", .{ tmp_path, plain_sid });
    defer gpa.free(stale_tmp);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stale_tmp, .data = "partial" });
    _ = try st.vaultMigrate();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(io, leftover, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(io, stale_tmp, .{}));

    // Verify encrypted artifact on disk does NOT start with PNG signature, yet decrypts cleanly.
    const enc_base = try gpa.print("{s}/{s}.artifacts/base.png.enc", .{ tmp_path, plain_sid });
    defer gpa.free(enc_base);
    const enc_bytes = try std.Io.Dir.cwd().readFileAlloc(io, enc_base, gpa, .limited(65536));
    defer gpa.free(enc_bytes);
    try std.testing.expect(!std.mem.startsWith(u8, enc_bytes, "\x89PNG"));
    const dec_base = try readArtifact(&st, gpa, plain_sid, "base.png");
    defer gpa.free(dec_base);
    try std.testing.expectEqualStrings(png_sig, dec_base);

    // 4. Vault locked -> 423 (error.VaultLocked) on list, read, and write.
    st.vaultLock();
    try std.testing.expectError(error.VaultLocked, listArtifactsJson(&st, gpa, plain_sid));
    try std.testing.expectError(error.VaultLocked, readArtifact(&st, gpa, plain_sid, "base.png"));
    try std.testing.expectError(error.VaultLocked, writeArtifact(&st, plain_sid, "plan.json", "{}"));

    // Unlock and delete encrypted session -> .artifacts directory must vanish!
    try st.vaultUnlock("test-passphrase-53", null, null);
    try st.deleteSession(plain_sid);
    const art_dir = try gpa.print("{s}/{s}.artifacts", .{ tmp_path, plain_sid });
    defer gpa.free(art_dir);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(io, art_dir, .{}));

    // 5. Orphan artifacts: listed without deleting; deleted only on explicit call.
    const orphan_dir = try gpa.print("{s}/s-orphan99.artifacts", .{tmp_path});
    defer gpa.free(orphan_dir);
    try std.Io.Dir.cwd().createDirPath(io, orphan_dir);
    var orphans = try listOrphanArtifacts(&st, gpa);
    defer orphans.deinit();
    try std.testing.expectEqual(@as(usize, 1), orphans.ids.len);
    try std.testing.expectEqualStrings("s-orphan99", orphans.ids[0]);
    try std.testing.expect(try deleteOrphanArtifact(&st, "s-orphan99"));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(io, orphan_dir, .{}));
}
