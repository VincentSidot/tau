//! Encrypted session file I/O (`<sid>.refs.json.enc`, framed append-only `<sid>.jsonl.enc`,
//! encrypted sidecar media `<sid>.media/*.enc`, and atomic `tau vault migrate`).

const std = @import("std");
const protocol = @import("protocol");
const store = @import("root.zig");
const store_io = @import("io.zig");
const vault_mod = @import("vault.zig");
const media_mod = @import("media.zig");
const artifacts_mod = @import("artifacts.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.vault_io);
const aegis = std.crypto.aead.aegis.Aegis256;

/// On-disk JSON envelope stored in `<dir_path>/<sid>.refs.json.enc`.
pub const EncryptedRefsEnvelope = struct {
    v: u32 = 1,
    dek_nonce_b64: []const u8,
    wrapped_dek_b64: []const u8,
    dek_tag_b64: []const u8,
    refs_nonce_b64: []const u8,
    refs_ct_b64: []const u8,
    refs_tag_b64: []const u8,
};

/// Formats `<dir_path>/<sid>.refs.json.enc`.
pub fn encRefsPath(gpa: Allocator, dir_path: []const u8, sid: []const u8) Allocator.Error![]u8 {
    return gpa.print("{s}/{s}.refs.json.enc", .{ dir_path, sid });
}

/// Formats `<dir_path>/<sid>.jsonl.enc`.
pub fn encJsonlPath(gpa: Allocator, dir_path: []const u8, sid: []const u8) Allocator.Error![]u8 {
    return gpa.print("{s}/{s}.jsonl.enc", .{ dir_path, sid });
}

/// Returns `true` when `<dir_path>/<sid>.refs.json.enc` exists on disk.
pub fn isEncryptedSession(gpa: Allocator, io: std.Io, dir_path: []const u8, sid: []const u8) store.Error!bool {
    const p = encRefsPath(gpa, dir_path, sid) catch return error.OutOfMemory;
    defer gpa.free(p);
    if (std.Io.Dir.cwd().openFile(io, p, .{ .mode = .read_only })) |f| {
        f.close(io);
        return true;
    } else |err| switch (err) {
        error.FileNotFound => return false,
        else => return error.IoFailed,
    }
}

/// Generates and caches a fresh random 256-bit `DEK_session` for a new encrypted session.
pub fn createSessionDek(vault: *vault_mod.Vault, gpa: Allocator, io: std.Io, sid: []const u8) store.Error![vault_mod.key_len]u8 {
    if (!vault.unlocked) return error.VaultLocked;
    var dek: [vault_mod.key_len]u8 = undefined;
    io.random(&dek);
    try vault.cacheDek(gpa, sid, dek);
    return dek;
}

/// Returns the unwrapped `DEK_session` for `sid` (from RAM cache or by unwrapping `<sid>.refs.json.enc`).
pub fn resolveSessionDek(
    vault: *vault_mod.Vault,
    gpa: Allocator,
    io: std.Io,
    dir_path: []const u8,
    sid: []const u8,
) store.Error![vault_mod.key_len]u8 {
    if (!vault.unlocked) return error.VaultLocked;
    if (vault.dek_cache.get(sid)) |cached| return cached;

    const p = encRefsPath(gpa, dir_path, sid) catch return error.OutOfMemory;
    defer gpa.free(p);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(2 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(raw);

    const parsed = std.json.parseFromSlice(EncryptedRefsEnvelope, gpa, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptSession,
    };
    defer parsed.deinit();

    const dek = try unwrapDekWithMk(vault.master_key, sid, parsed.value);
    try vault.cacheDek(gpa, sid, dek);
    return dek;
}

/// Atomically writes `<dir_path>/<sid>.refs.json.enc` wrapping `DEK_session` under `MK`
/// and encrypting `SessionRefs` JSON under `DEK_session`.
pub fn writeEncryptedRefsAtomic(
    vault: *vault_mod.Vault,
    gpa: Allocator,
    io: std.Io,
    dir_path: []const u8,
    sid: []const u8,
    dek: [vault_mod.key_len]u8,
    refs: protocol.SessionRefs,
) store.Error!void {
    if (!vault.unlocked) return error.VaultLocked;
    const final_path = encRefsPath(gpa, dir_path, sid) catch return error.OutOfMemory;
    defer gpa.free(final_path);
    const tmp_path = gpa.print("{s}.tmp", .{final_path}) catch return error.OutOfMemory;
    defer gpa.free(tmp_path);

    const plain_refs = std.json.Stringify.valueAlloc(gpa, refs, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    defer gpa.free(plain_refs);

    var dek_nonce: [vault_mod.nonce_len]u8 = undefined;
    io.random(&dek_nonce);
    var wrapped_dek: [vault_mod.key_len]u8 = undefined;
    var dek_tag: [vault_mod.tag_len]u8 = undefined;
    var dek_aad_buf: [128]u8 = undefined;
    const dek_aad = std.mem.print(&dek_aad_buf, "tau-dek-v1:{s}", .{sid}) catch return error.InvalidSessionId;
    aegis.encrypt(&wrapped_dek, &dek_tag, &dek, dek_aad, dek_nonce, vault.master_key);

    var refs_nonce: [vault_mod.nonce_len]u8 = undefined;
    io.random(&refs_nonce);
    const refs_ct = gpa.alloc(u8, plain_refs.len) catch return error.OutOfMemory;
    defer gpa.free(refs_ct);
    var refs_tag: [vault_mod.tag_len]u8 = undefined;
    var refs_aad_buf: [128]u8 = undefined;
    const refs_aad = std.mem.print(&refs_aad_buf, "tau-refs-v1:{s}", .{sid}) catch return error.InvalidSessionId;
    aegis.encrypt(refs_ct, &refs_tag, plain_refs, refs_aad, refs_nonce, dek);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const env: EncryptedRefsEnvelope = .{
        .v = 1,
        .dek_nonce_b64 = try vault_mod.encodeB64Alloc(a, &dek_nonce),
        .wrapped_dek_b64 = try vault_mod.encodeB64Alloc(a, &wrapped_dek),
        .dek_tag_b64 = try vault_mod.encodeB64Alloc(a, &dek_tag),
        .refs_nonce_b64 = try vault_mod.encodeB64Alloc(a, &refs_nonce),
        .refs_ct_b64 = try vault_mod.encodeB64Alloc(a, refs_ct),
        .refs_tag_b64 = try vault_mod.encodeB64Alloc(a, &refs_tag),
    };

    const body = std.json.Stringify.valueAlloc(gpa, env, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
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

/// Reads and decrypts `<dir_path>/<sid>.refs.json.enc`, caching its `DEK_session`.
pub fn loadEncryptedRefsFile(
    vault: *vault_mod.Vault,
    gpa: Allocator,
    io: std.Io,
    dir_path: []const u8,
    sid: []const u8,
) store.Error!store.OwnedRefs {
    try store_io.validateSessionId(sid);
    if (!vault.unlocked) return error.VaultLocked;

    const p = encRefsPath(gpa, dir_path, sid) catch return error.OutOfMemory;
    defer gpa.free(p);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(2 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(raw);

    const parsed = std.json.parseFromSlice(EncryptedRefsEnvelope, gpa, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptSession,
    };
    defer parsed.deinit();

    const dek = try unwrapDekWithMk(vault.master_key, sid, parsed.value);
    try vault.cacheDek(gpa, sid, dek);

    var refs_nonce: [vault_mod.nonce_len]u8 = undefined;
    var refs_tag: [vault_mod.tag_len]u8 = undefined;
    vault_mod.decodeFixedB64(vault_mod.nonce_len, parsed.value.refs_nonce_b64, &refs_nonce) catch return error.CorruptSession;
    vault_mod.decodeFixedB64(vault_mod.tag_len, parsed.value.refs_tag_b64, &refs_tag) catch return error.CorruptSession;

    const ct_len = std.base64.standard.Decoder.calcSizeForSlice(parsed.value.refs_ct_b64) catch return error.CorruptSession;
    const ct = gpa.alloc(u8, ct_len) catch return error.OutOfMemory;
    defer gpa.free(ct);
    std.base64.standard.Decoder.decode(ct, parsed.value.refs_ct_b64) catch return error.CorruptSession;

    const pt = gpa.alloc(u8, ct_len) catch return error.OutOfMemory;
    defer gpa.free(pt);
    var refs_aad_buf: [128]u8 = undefined;
    const refs_aad = std.mem.print(&refs_aad_buf, "tau-refs-v1:{s}", .{sid}) catch return error.InvalidSessionId;
    aegis.decrypt(pt, ct, refs_tag, refs_aad, refs_nonce, dek) catch return error.CorruptSession;

    return store_io.parseRefsJson(gpa, pt);
}

/// Appends one AEAD-framed `SessionNode` record to `<dir_path>/<sid>.jsonl.enc` in `O(1)`.
/// Frame layout: `[seq: u32 LE][ct_len: u32 LE][nonce: 32B][tag: 16B][ciphertext: ct_len B]`.
pub fn appendEncryptedNode(
    gpa: Allocator,
    io: std.Io,
    dir_path: []const u8,
    sid: []const u8,
    dek: [vault_mod.key_len]u8,
    seq: u32,
    node: protocol.SessionNode,
    create_new: bool,
) store.Error!void {
    const path = encJsonlPath(gpa, dir_path, sid) catch return error.OutOfMemory;
    defer gpa.free(path);
    const plain = std.json.Stringify.valueAlloc(gpa, node, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    defer gpa.free(plain);

    const frame_hdr_len = 8 + vault_mod.nonce_len + vault_mod.tag_len;
    const frame = gpa.alloc(u8, frame_hdr_len + plain.len) catch return error.OutOfMemory;
    defer gpa.free(frame);

    std.mem.writeInt(u32, frame[0..4], seq, .little);
    std.mem.writeInt(u32, frame[4..8], @intCast(plain.len), .little);
    var nonce: [vault_mod.nonce_len]u8 = undefined;
    io.random(&nonce);
    @memcpy(frame[8 .. 8 + vault_mod.nonce_len], &nonce);

    var aad_buf: [144]u8 = undefined;
    const aad = std.mem.print(&aad_buf, "tau-node-v1:{s}:{d}", .{ sid, seq }) catch return error.InvalidSessionId;
    var tag: [vault_mod.tag_len]u8 = undefined;
    aegis.encrypt(frame[frame_hdr_len..], &tag, plain, aad, nonce, dek);
    @memcpy(frame[8 + vault_mod.nonce_len .. frame_hdr_len], &tag);

    var file = if (create_new)
        std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return error.IoFailed
    else
        std.Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only }) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            else => return error.IoFailed,
        };
    defer file.close(io);

    const stat = file.stat(io) catch return error.IoFailed;
    file.writePositionalAll(io, frame, stat.size) catch return error.IoFailed;
}

/// Reads and decrypts every framed node from `<dir_path>/<sid>.jsonl.enc`, enforcing
/// strict monotonic sequence numbers (`0, 1, 2, ...`) via AAD to detect tampering or reordering.
pub fn loadEncryptedNodesFile(
    vault: *vault_mod.Vault,
    gpa: Allocator,
    io: std.Io,
    dir_path: []const u8,
    sid: []const u8,
) store.Error!store.OwnedNodes {
    try store_io.validateSessionId(sid);
    const dek = try resolveSessionDek(vault, gpa, io, dir_path, sid);

    const path = encJsonlPath(gpa, dir_path, sid) catch return error.OutOfMemory;
    defer gpa.free(path);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(raw);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var list: std.ArrayList(protocol.SessionNode) = .empty;
    errdefer list.deinit(a);

    const frame_hdr_len = 8 + vault_mod.nonce_len + vault_mod.tag_len;
    var off: usize = 0;
    var expected_seq: u32 = 0;
    while (off < raw.len) {
        if (off + frame_hdr_len > raw.len) return error.CorruptSession;
        const seq = std.mem.readInt(u32, raw[off..][0..4], .little);
        const ct_len = std.mem.readInt(u32, raw[off + 4 ..][0..4], .little);
        if (seq != expected_seq) return error.CorruptSession;
        if (off + frame_hdr_len + ct_len > raw.len) return error.CorruptSession;

        const nonce: [vault_mod.nonce_len]u8 = raw[off + 8 ..][0..vault_mod.nonce_len].*;
        const tag: [vault_mod.tag_len]u8 = raw[off + 8 + vault_mod.nonce_len ..][0..vault_mod.tag_len].*;
        const ct = raw[off + frame_hdr_len .. off + frame_hdr_len + ct_len];

        const pt = gpa.alloc(u8, ct_len) catch return error.OutOfMemory;
        defer gpa.free(pt);

        var aad_buf: [144]u8 = undefined;
        const aad = std.mem.print(&aad_buf, "tau-node-v1:{s}:{d}", .{ sid, seq }) catch return error.InvalidSessionId;
        aegis.decrypt(pt, ct, tag, aad, nonce, dek) catch return error.CorruptSession;

        const node = std.json.parseFromSliceLeaky(protocol.SessionNode, a, pt, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptSession,
        };
        list.append(a, node) catch return error.OutOfMemory;
        off += frame_hdr_len + ct_len;
        expected_seq += 1;
    }

    const slice = list.toOwnedSlice(a) catch return error.OutOfMemory;
    return .{ .arena = arena, .nodes = slice };
}

/// Atomically migrates every cleartext `<sid>.refs.json` + `<sid>.jsonl` + `<sid>.media/*`
/// session in `st.dir_path` into AEAD-encrypted files, verifying each session before removing cleartext.
/// Caller MUST hold `st.mu`.
pub fn migratePlainSessionsLocked(st: *store.Store) store.Error!protocol.vault.VaultMigrateResponse {
    if (!st.vault.initialized) return error.VaultNotInitialized;
    if (!st.vault.unlocked) return error.VaultLocked;

    var dir = std.Io.Dir.cwd().openDir(st.io, st.dir_path, .{ .iterate = true }) catch return error.IoFailed;
    defer dir.close(st.io);

    var sids: std.ArrayList([]u8) = .empty;
    defer {
        for (sids.items) |s| st.gpa.free(s);
        sids.deinit(st.gpa);
    }
    var enc_sids: std.ArrayList([]u8) = .empty;
    defer {
        for (enc_sids.items) |s| st.gpa.free(s);
        enc_sids.deinit(st.gpa);
    }

    var it = dir.iterate();
    while (it.next(st.io) catch return error.IoFailed) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, ".refs.json")) {
            const sid = entry.name[0 .. entry.name.len - ".refs.json".len];
            const dup = st.gpa.dupe(u8, sid) catch return error.OutOfMemory;
            sids.append(st.gpa, dup) catch {
                st.gpa.free(dup);
                return error.OutOfMemory;
            };
        } else if (std.mem.endsWith(u8, entry.name, ".refs.json.enc")) {
            const sid = entry.name[0 .. entry.name.len - ".refs.json.enc".len];
            const dup = st.gpa.dupe(u8, sid) catch return error.OutOfMemory;
            enc_sids.append(st.gpa, dup) catch {
                st.gpa.free(dup);
                return error.OutOfMemory;
            };
        }
    }

    var migrated: u32 = 0;
    var skipped: u32 = 0;
    var failed: u32 = 0;

    for (sids.items) |sid| {
        if (try isEncryptedSession(st.gpa, st.io, st.dir_path, sid)) {
            skipped += 1;
            continue;
        }
        migrateOneSessionLocked(st, sid) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                failed += 1;
                continue;
            },
        };
        migrated += 1;
    }
    // Also encrypt any legacy cleartext artifacts inside already-encrypted sessions (`#53`).
    for (enc_sids.items) |sid| {
        _ = artifacts_mod.migrateSessionArtifactsLocked(st, sid) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
    }
    return .{ .migrated = migrated, .skipped = skipped, .failed = failed };
}

/// Atomically encrypts a single cleartext session (`<sid>.refs.json`, `<sid>.jsonl`,
/// `<sid>.media/*`, and `<sid>.artifacts/*`) under a fresh `DEK_session`. Caller MUST hold `st.mu`.
pub fn migrateOneSessionLocked(st: *store.Store, sid: []const u8) store.Error!void {
    var refs = try store_io.loadRefsFile(st.gpa, st.io, st.dir_path, sid);
    defer refs.deinit();
    var nodes = try store_io.loadAllNodesFile(st.gpa, st.io, st.dir_path, sid);
    defer nodes.deinit();

    const dek = try createSessionDek(&st.vault, st.gpa, st.io, sid);
    errdefer st.vault.evictDek(st.gpa, sid);

    var img_arena = std.heap.ArenaAllocator.init(st.gpa);
    defer img_arena.deinit();
    const ia = img_arena.allocator();

    var old_media_files: std.ArrayList([]u8) = .empty;
    defer {
        for (old_media_files.items) |p| st.gpa.free(p);
        old_media_files.deinit(st.gpa);
    }

    // Rewrite nodes into `<sid>.jsonl.enc` (re-encrypting any plain sidecar media refs too).
    for (nodes.nodes, 0..) |node_in, idx| {
        var node = node_in;
        if (node.images.len > 0) {
            const mapped = ia.alloc([]const u8, node.images.len) catch return error.OutOfMemory;
            for (node.images, 0..) |uri, j| {
                if (media_mod.mediaFilename(uri)) |fname| {
                    if (!std.mem.endsWith(u8, fname, ".enc")) {
                        const old_path = media_mod.mediaFilePath(st.gpa, st.dir_path, sid, fname) catch return error.OutOfMemory;
                        if (std.Io.Dir.cwd().readFileAlloc(st.io, old_path, st.gpa, .limited(media_mod.max_media_bytes))) |raw_bytes| {
                            defer st.gpa.free(raw_bytes);
                            const dot = std.mem.findScalarLast(u8, fname, '.');
                            const ext = if (dot) |d| fname[d + 1 ..] else "bin";
                            const enc_name = vault_mod.encryptedMediaFilename(ia, dek, raw_bytes, ext) catch return error.OutOfMemory;
                            try writeEncryptedMediaFile(st.gpa, st.io, st.dir_path, sid, dek, enc_name, raw_bytes);
                            mapped[j] = ia.print("{s}{s}", .{ media_mod.media_ref_prefix, enc_name }) catch return error.OutOfMemory;
                            old_media_files.append(st.gpa, old_path) catch {
                                st.gpa.free(old_path);
                                return error.OutOfMemory;
                            };
                            continue;
                        } else |_| {
                            st.gpa.free(old_path);
                        }
                    }
                }
                mapped[j] = uri;
            }
            node.images = mapped;
        }
        try appendEncryptedNode(st.gpa, st.io, st.dir_path, sid, dek, @intCast(idx), node, idx == 0);
    }

    try writeEncryptedRefsAtomic(&st.vault, st.gpa, st.io, st.dir_path, sid, dek, refs.refs);

    // Verify encrypted files decrypt cleanly before deleting cleartext originals.
    var verify_refs = try loadEncryptedRefsFile(&st.vault, st.gpa, st.io, st.dir_path, sid);
    verify_refs.deinit();
    var verify_nodes = try loadEncryptedNodesFile(&st.vault, st.gpa, st.io, st.dir_path, sid);
    verify_nodes.deinit();

    const rpath = store_io.refsPath(st.gpa, st.dir_path, sid) catch return error.OutOfMemory;
    defer st.gpa.free(rpath);
    const jpath = store_io.jsonlPath(st.gpa, st.dir_path, sid) catch return error.OutOfMemory;
    defer st.gpa.free(jpath);
    std.Io.Dir.cwd().deleteFile(st.io, rpath) catch |err| log.debug("migrate unlink refs skipped: {t}", .{err});
    std.Io.Dir.cwd().deleteFile(st.io, jpath) catch |err| log.debug("migrate unlink jsonl skipped: {t}", .{err});
    for (old_media_files.items) |mp| {
        std.Io.Dir.cwd().deleteFile(st.io, mp) catch |err| log.debug("migrate unlink media skipped: {t}", .{err});
    }
    _ = try artifacts_mod.migrateSessionArtifactsLocked(st, sid);
    st.cache.invalidate(st.gpa, sid);
}

/// Encrypts `raw_bytes` with `DEK_session` and writes `<dir_path>/<sid>.media/<enc_filename>` atomically.
pub fn writeEncryptedMediaFile(
    gpa: Allocator,
    io: std.Io,
    dir_path: []const u8,
    sid: []const u8,
    dek: [vault_mod.key_len]u8,
    enc_filename: []const u8,
    raw_bytes: []const u8,
) store.Error!void {
    const mdir = media_mod.mediaDirPath(gpa, dir_path, sid) catch return error.OutOfMemory;
    defer gpa.free(mdir);
    std.Io.Dir.cwd().createDirPath(io, mdir) catch return error.IoFailed;

    const final_path = media_mod.mediaFilePath(gpa, dir_path, sid, enc_filename) catch return error.OutOfMemory;
    defer gpa.free(final_path);
    if (std.Io.Dir.cwd().openFile(io, final_path, .{ .mode = .read_only })) |existing| {
        existing.close(io);
        return;
    } else |err| {
        log.debug("encrypted media not cached yet ({t}), writing", .{err});
    }

    var aad_buf: [256]u8 = undefined;
    const aad = std.mem.print(&aad_buf, "tau-media-v1:{s}:{s}", .{ sid, enc_filename }) catch return error.InvalidSessionId;
    const sealed = vault_mod.sealBlob(gpa, io, dek, aad, raw_bytes) catch return error.OutOfMemory;
    defer gpa.free(sealed);

    const tmp_path = gpa.print("{s}.tmp", .{final_path}) catch return error.OutOfMemory;
    defer gpa.free(tmp_path);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = sealed }) catch return error.IoFailed;
    std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), final_path, io) catch return error.IoFailed;
}

/// Reads and decrypts `<dir_path>/<sid>.media/<enc_filename>` using `DEK_session`.
pub fn readEncryptedMediaFile(
    vault: *vault_mod.Vault,
    gpa: Allocator,
    io: std.Io,
    dir_path: []const u8,
    sid: []const u8,
    enc_filename: []const u8,
) store.Error![]u8 {
    const dek = try resolveSessionDek(vault, gpa, io, dir_path, sid);
    const fpath = media_mod.mediaFilePath(gpa, dir_path, sid, enc_filename) catch return error.OutOfMemory;
    defer gpa.free(fpath);
    const sealed = std.Io.Dir.cwd().readFileAlloc(io, fpath, gpa, .limited(media_mod.max_media_bytes + 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.NodeNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(sealed);

    var aad_buf: [256]u8 = undefined;
    const aad = std.mem.print(&aad_buf, "tau-media-v1:{s}:{s}", .{ sid, enc_filename }) catch return error.InvalidSessionId;
    return vault_mod.openBlob(gpa, dek, aad, sealed);
}

fn unwrapDekWithMk(mk: [vault_mod.key_len]u8, sid: []const u8, env: EncryptedRefsEnvelope) store.Error![vault_mod.key_len]u8 {
    var dek_nonce: [vault_mod.nonce_len]u8 = undefined;
    var wrapped_dek: [vault_mod.key_len]u8 = undefined;
    var dek_tag: [vault_mod.tag_len]u8 = undefined;
    vault_mod.decodeFixedB64(vault_mod.nonce_len, env.dek_nonce_b64, &dek_nonce) catch return error.CorruptSession;
    vault_mod.decodeFixedB64(vault_mod.key_len, env.wrapped_dek_b64, &wrapped_dek) catch return error.CorruptSession;
    vault_mod.decodeFixedB64(vault_mod.tag_len, env.dek_tag_b64, &dek_tag) catch return error.CorruptSession;

    var aad_buf: [128]u8 = undefined;
    const aad = std.mem.print(&aad_buf, "tau-dek-v1:{s}", .{sid}) catch return error.InvalidSessionId;
    var dek: [vault_mod.key_len]u8 = undefined;
    aegis.decrypt(&dek, &wrapped_dek, dek_tag, aad, dek_nonce, mk) catch return error.CorruptSession;
    return dek;
}
