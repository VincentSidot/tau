//! Content-addressed sidecar media storage for session images (`#31`).
//!
//! Externalizes inline `data:image/...;base64,...` URIs out of `<sid>.jsonl` into
//! deduplicated files under `<sessions_dir>/<sid>.media/<sha256>.<ext>` (or strictly
//! in RAM inside `MemStore` for `--private` `p-*` sessions). Resolves `media:<file>`
//! references back to `file://<abs_path>` (when Neutrino `#159` advertises support)
//! or inline `data:<mime>;base64,...` on demand with zero KV-cache invalidation.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("root.zig");
const store_io = @import("io.zig");
const vault_mod = @import("vault.zig");
const vault_io = @import("vault_io.zig");

const log = std.log.scoped(.store);
const Allocator = std.mem.Allocator;

/// URI prefix stored in `<sid>.jsonl` for sidecar media files.
pub const media_ref_prefix: []const u8 = "media:";

/// Maximum raw decoded image bytes accepted per sidecar file (32 MiB).
pub const max_media_bytes: usize = 32 << 20;

/// Returns `true` when `uri` is a valid `media:<filename>` sidecar reference.
pub fn isMediaRef(uri: []const u8) bool {
    return mediaFilename(uri) != null;
}

/// Extracts the validated filename from a `media:<filename>` URI, or `null`.
pub fn mediaFilename(uri: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, uri, media_ref_prefix)) return null;
    const name = uri[media_ref_prefix.len..];
    if (!isSafeMediaFilename(name)) return null;
    return name;
}

/// Rejects empty, overly long, traversal, or non-portable media filenames.
pub fn isSafeMediaFilename(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (name[0] == '.' or std.mem.find(u8, name, "..") != null) return false;
    for (name) |c| {
        const ok = (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or
            c == '.' or c == '-' or c == '_';
        if (!ok) return false;
    }
    return true;
}

/// Maps a sidecar media filename extension to its HTTP MIME type (stripping `.enc` when encrypted).
pub fn mimeFromFilename(name: []const u8) []const u8 {
    const clean = if (std.mem.endsWith(u8, name, ".enc")) name[0 .. name.len - ".enc".len] else name;
    if (std.mem.endsWith(u8, clean, ".png")) return "image/png";
    if (std.mem.endsWith(u8, clean, ".jpg") or std.mem.endsWith(u8, clean, ".jpeg")) return "image/jpeg";
    if (std.mem.endsWith(u8, clean, ".webp")) return "image/webp";
    if (std.mem.endsWith(u8, clean, ".gif")) return "image/gif";
    return "application/octet-stream";
}

/// Formats `<dir_path>/<sid>.media`.
pub fn mediaDirPath(gpa: Allocator, dir_path: []const u8, sid: []const u8) Allocator.Error![]u8 {
    return gpa.print("{s}/{s}.media", .{ dir_path, sid });
}

/// Formats `<dir_path>/<sid>.media/<filename>`.
pub fn mediaFilePath(gpa: Allocator, dir_path: []const u8, sid: []const u8, filename: []const u8) Allocator.Error![]u8 {
    return gpa.print("{s}/{s}.media/{s}", .{ dir_path, sid, filename });
}

/// Arena-owned list of externalized image URIs (zero heap allocation when empty).
pub const ExternalizedImages = struct {
    arena: ?std.heap.ArenaAllocator = null,
    images: []const []const u8,

    /// Releases arena storage if allocated.
    pub fn deinit(self: *ExternalizedImages) void {
        if (self.arena) |*a| a.deinit();
    }
};

/// Externalizes inline `data:image/...;base64,...` entries into sidecar files
/// (or RAM for `--private` sessions). Caller MUST hold `st.mu`.
pub fn externalizeImagesLocked(
    st: *store.Store,
    sid: []const u8,
    images: []const []const u8,
) store.Error!ExternalizedImages {
    if (images.len == 0) return .{ .images = images };

    var any_data_uri = false;
    for (images) |uri| {
        if (parseDataImageUri(uri) != null) {
            any_data_uri = true;
            break;
        }
    }
    if (!any_data_uri) return .{ .images = images };

    var arena = std.heap.ArenaAllocator.init(st.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const out = a.alloc([]const u8, images.len) catch return error.OutOfMemory;
    const is_private = protocol.isPrivateSessionId(sid);
    const is_encrypted = !is_private and try vault_io.isEncryptedSession(st.gpa, st.io, st.dir_path, sid);
    const session_dek: ?[vault_mod.key_len]u8 = if (is_encrypted)
        try vault_io.resolveSessionDek(&st.vault, st.gpa, st.io, st.dir_path, sid)
    else
        null;

    for (images, 0..) |uri, idx| {
        const parsed = parseDataImageUri(uri) orelse {
            out[idx] = a.dupe(u8, uri) catch return error.OutOfMemory;
            continue;
        };
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(parsed.b64) catch {
            out[idx] = a.dupe(u8, uri) catch return error.OutOfMemory;
            continue;
        };
        if (decoded_len == 0 or decoded_len > max_media_bytes) {
            out[idx] = a.dupe(u8, uri) catch return error.OutOfMemory;
            continue;
        }
        const raw = st.gpa.alloc(u8, decoded_len) catch return error.OutOfMemory;
        defer st.gpa.free(raw);
        std.base64.standard.Decoder.decode(raw, parsed.b64) catch {
            out[idx] = a.dupe(u8, uri) catch return error.OutOfMemory;
            continue;
        };

        out[idx] = try storeRawMediaLocked(st, a, sid, is_private, session_dek, parsed.ext, raw);
    }

    return .{ .arena = arena, .images = out };
}

/// Persists raw image bytes directly as content-addressed session media (`#89`),
/// returning an owned `"media:<filename>"` reference identical to `externalizeImagesLocked`.
/// Handles plain disk sessions, encrypted vault sessions (`.enc`), and RAM-only `--private` sessions.
pub fn putMediaBytes(
    st: *store.Store,
    gpa: Allocator,
    sid: []const u8,
    ext: []const u8,
    raw: []const u8,
) store.Error![]u8 {
    try store_io.validateSessionId(sid);
    if (raw.len == 0 or raw.len > max_media_bytes) return error.IoFailed;

    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);
    const is_private = protocol.isPrivateSessionId(sid);
    const is_encrypted = !is_private and try vault_io.isEncryptedSession(st.gpa, st.io, st.dir_path, sid);
    const session_dek: ?[vault_mod.key_len]u8 = if (is_encrypted)
        try vault_io.resolveSessionDek(&st.vault, st.gpa, st.io, st.dir_path, sid)
    else
        null;
    return storeRawMediaLocked(st, gpa, sid, is_private, session_dek, ext, raw);
}

fn storeRawMediaLocked(
    st: *store.Store,
    a: Allocator,
    sid: []const u8,
    is_private: bool,
    session_dek: ?[vault_mod.key_len]u8,
    ext: []const u8,
    raw: []const u8,
) store.Error![]u8 {
    if (is_private) {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        const filename = a.print("{s}.{s}", .{ hex, ext }) catch return error.OutOfMemory;
        defer a.free(filename);
        try st.mem.putMedia(st.gpa, sid, filename, raw);
        return a.print("{s}{s}", .{ media_ref_prefix, filename }) catch return error.OutOfMemory;
    }
    if (session_dek) |dek| {
        const enc_name = vault_mod.encryptedMediaFilename(a, dek, raw, ext) catch return error.OutOfMemory;
        defer a.free(enc_name);
        try vault_io.writeEncryptedMediaFile(st.gpa, st.io, st.dir_path, sid, dek, enc_name, raw);
        return a.print("{s}{s}", .{ media_ref_prefix, enc_name }) catch return error.OutOfMemory;
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const filename = a.print("{s}.{s}", .{ hex, ext }) catch return error.OutOfMemory;
    defer a.free(filename);
    try writeSidecarAtomic(st.gpa, st.io, st.dir_path, sid, filename, raw);
    return a.print("{s}{s}", .{ media_ref_prefix, filename }) catch return error.OutOfMemory;
}

/// Reads raw bytes for `filename` from `<sid>.media/` (or RAM for `--private`).
/// Caller owns returned slice.
pub fn readMediaBytes(
    st: *store.Store,
    gpa: Allocator,
    sid: []const u8,
    filename: []const u8,
) store.Error![]u8 {
    try store_io.validateSessionId(sid);
    if (!isSafeMediaFilename(filename)) return error.InvalidSessionId;

    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);
    return readMediaBytesLocked(st, gpa, sid, filename);
}

fn readMediaBytesLocked(
    st: *store.Store,
    gpa: Allocator,
    sid: []const u8,
    filename: []const u8,
) store.Error![]u8 {
    if (protocol.isPrivateSessionId(sid)) {
        return st.mem.getMediaAlloc(gpa, sid, filename);
    }
    if (std.mem.endsWith(u8, filename, ".enc")) {
        return vault_io.readEncryptedMediaFile(&st.vault, gpa, st.io, st.dir_path, sid, filename);
    }
    const fpath = mediaFilePath(gpa, st.dir_path, sid, filename) catch return error.OutOfMemory;
    defer gpa.free(fpath);
    return std.Io.Dir.cwd().readFileAlloc(st.io, fpath, gpa, .limited(max_media_bytes)) catch |err| switch (err) {
        error.FileNotFound => return error.NodeNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
}

/// Best-effort recursive removal of `mdir` (`<dir_path>/<sid>.media`).
pub fn deleteMediaDirPath(st: *store.Store, sid: []const u8, mdir: []const u8) void {
    std.Io.Dir.cwd().deleteTree(st.io, mdir) catch |err| {
        log.debug("sidecar media cleanup skipped for {s}: {t}", .{ sid, err });
    };
}

/// Returns `<dir_path>/<sid>.media` path (caller owns memory).
pub fn mediaDirPathAlloc(gpa: Allocator, dir_path: []const u8, sid: []const u8) store.Error![]u8 {
    return mediaDirPath(gpa, dir_path, sid) catch return error.OutOfMemory;
}

/// Returns `true` when `sid` has any uploaded/externalized sidecar media file (plain, encrypted, or RAM, `#104`).
pub fn hasAnyMedia(st: *store.Store, sid: []const u8) bool {
    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);
    if (protocol.isPrivateSessionId(sid)) return st.mem.hasAnyMedia(sid);
    const mdir = mediaDirPath(st.gpa, st.dir_path, sid) catch return false;
    defer st.gpa.free(mdir);
    var dir = std.Io.Dir.cwd().openDir(st.io, mdir, .{ .iterate = true }) catch return false;
    defer dir.close(st.io);
    var it = dir.iterate();
    while (it.next(st.io) catch null) |entry| {
        if (entry.kind == .file and !std.mem.endsWith(u8, entry.name, ".tmp")) return true;
    }
    return false;
}

/// Collects 64-char hex SHA-256 digests of `sid`'s media that are NOT shared by any
/// other active private session (or disk session `<other>.media/<sha>.*`), so `DELETE`
/// can ask Neutrino to drop them (`DELETE /v1/media/:sha256`, `#91`).
pub fn collectExclusiveMediaSha256sAlloc(
    st: *store.Store,
    gpa: Allocator,
    sid: []const u8,
) Allocator.Error![][]u8 {
    st.mu.lockUncancelable(st.io);
    defer st.mu.unlock(st.io);
    if (!protocol.isPrivateSessionId(sid)) return &.{};
    const candidates = try st.mem.collectExclusiveMediaSha256sAlloc(gpa, sid);
    if (candidates.len == 0) return candidates;

    // Exclude any SHA-256 also referenced on disk by a non-private session.
    var kept: std.ArrayList([]u8) = .empty;
    errdefer {
        for (kept.items) |s| gpa.free(s);
        kept.deinit(gpa);
    }
    var disk_hashes: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var kit = disk_hashes.keyIterator();
        while (kit.next()) |k| gpa.free(k.*);
        disk_hashes.deinit(gpa);
    }
    if (std.Io.Dir.cwd().openDir(st.io, st.dir_path, .{ .iterate = true })) |dir_val| {
        var dir = dir_val;
        defer dir.close(st.io);
        var it = dir.iterate();
        while (it.next(st.io) catch null) |entry| {
            if (entry.kind != .directory or !std.mem.endsWith(u8, entry.name, ".media")) continue;
            const mpath = gpa.print("{s}/{s}", .{ st.dir_path, entry.name }) catch continue;
            defer gpa.free(mpath);
            var mdir = std.Io.Dir.cwd().openDir(st.io, mpath, .{ .iterate = true }) catch continue;
            defer mdir.close(st.io);
            var mit = mdir.iterate();
            while (mit.next(st.io) catch null) |me| {
                if (mediaSha256Hex(me.name)) |hex| {
                    if (!disk_hashes.contains(hex)) {
                        const hdup = gpa.dupe(u8, hex) catch continue;
                        disk_hashes.put(gpa, hdup, {}) catch gpa.free(hdup);
                    }
                }
            }
        }
    } else |err| {
        log.debug("disk media scan skipped for {s}: {t}", .{ sid, err });
    }

    for (candidates) |hex| {
        if (disk_hashes.contains(hex)) {
            gpa.free(hex);
        } else {
            try kept.append(gpa, hex);
        }
    }
    gpa.free(candidates);
    return kept.toOwnedSlice(gpa);
}

/// Extracts the 64-char hex SHA-256 prefix from a sidecar `<sha256>.<ext>` filename.
pub fn mediaSha256Hex(filename: []const u8) ?[]const u8 {
    if (filename.len < 65 or filename[64] != '.') return null;
    const hex = filename[0..64];
    for (hex) |c| {
        const is_hex = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
        if (!is_hex) return null;
    }
    return hex;
}

/// Optional callback used to ensure media bytes are cached in Neutrino's `/v1/media` store (`#159`).
pub const MediaUploader = struct {
    ctx: *anyopaque,
    ensureFn: *const fn (ctx: *anyopaque, gpa: Allocator, sha256_hex: []const u8, raw_bytes: []const u8) bool,
};

/// Options controlling how `media:<file>` refs are resolved for LLM requests.
pub const ResolveOptions = struct {
    prefer_file_url: bool = false,
    media_uploader: ?MediaUploader = null,
};

/// Arena-owned resolved session nodes ready for `llm.encodeChatRequestBody`.
/// Zero allocations when no node contains a `media:` reference.
pub const ResolvedNodes = struct {
    arena: ?std.heap.ArenaAllocator = null,
    nodes: []const protocol.SessionNode,

    /// Releases arena storage if allocated.
    pub fn deinit(self: *ResolvedNodes) void {
        if (self.arena) |*a| a.deinit();
    }
};

/// Resolves every `media:<file>` URI in `nodes` into:
/// 1. `neutrino://media/<sha256>` when `opts.media_uploader` succeeds (`neutrino#159`),
/// 2. `file://<abs_path>` when `opts.prefer_file_url` is true (disk sessions only), or
/// 3. inline `data:<mime>;base64,...` fallback.
/// Legacy inline data URIs pass through untouched.
pub fn resolveNodesForLlm(
    st: *store.Store,
    gpa: Allocator,
    sid: []const u8,
    nodes: []const protocol.SessionNode,
    opts: ResolveOptions,
) store.Error!ResolvedNodes {
    var has_media_ref = false;
    outer: for (nodes) |n| {
        for (n.images) |uri| {
            if (isMediaRef(uri)) {
                has_media_ref = true;
                break :outer;
            }
        }
    }
    if (!has_media_ref) return .{ .nodes = nodes };

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const is_private = protocol.isPrivateSessionId(sid);
    const use_file_url = opts.prefer_file_url and !is_private;
    const abs_dir: ?[]u8 = if (use_file_url) try resolveAbsDirAlloc(a, st.io, st.dir_path) else null;

    const cloned = a.alloc(protocol.SessionNode, nodes.len) catch return error.OutOfMemory;
    var uploaded_cache: std.StringHashMapUnmanaged(bool) = .empty;
    defer uploaded_cache.deinit(a);

    for (nodes, 0..) |node, i| {
        cloned[i] = node;
        if (node.images.len == 0) continue;

        var node_has_ref = false;
        for (node.images) |u| {
            if (isMediaRef(u)) {
                node_has_ref = true;
                break;
            }
        }
        if (!node_has_ref) continue;

        const imgs = a.alloc([]const u8, node.images.len) catch return error.OutOfMemory;
        for (node.images, 0..) |uri, j| {
            const fname = mediaFilename(uri) orelse {
                imgs[j] = uri;
                continue;
            };
            const is_enc_file = std.mem.endsWith(u8, fname, ".enc");
            if (opts.media_uploader) |uploader| {
                if (is_enc_file) {
                    const raw = try readMediaBytes(st, gpa, sid, fname);
                    defer gpa.free(raw);
                    var digest: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
                    const hex = std.fmt.bytesToHex(digest, .lower);
                    const sha_key = a.dupe(u8, &hex) catch return error.OutOfMemory;
                    const ok = if (uploaded_cache.get(sha_key)) |cached| cached else blk: {
                        const res = uploader.ensureFn(uploader.ctx, gpa, sha_key, raw);
                        uploaded_cache.put(a, sha_key, res) catch return error.OutOfMemory;
                        break :blk res;
                    };
                    if (ok) {
                        imgs[j] = a.print("neutrino://media/{s}", .{sha_key}) catch return error.OutOfMemory;
                        continue;
                    }
                } else if (mediaSha256Hex(fname)) |sha_hex| {
                    const ok = if (uploaded_cache.get(sha_hex)) |cached| cached else blk: {
                        const raw = try readMediaBytes(st, gpa, sid, fname);
                        defer gpa.free(raw);
                        const res = uploader.ensureFn(uploader.ctx, gpa, sha_hex, raw);
                        uploaded_cache.put(a, sha_hex, res) catch return error.OutOfMemory;
                        break :blk res;
                    };
                    if (ok) {
                        imgs[j] = a.print("neutrino://media/{s}", .{sha_hex}) catch return error.OutOfMemory;
                        continue;
                    }
                }
            }
            if (use_file_url and !is_enc_file) {
                const base = abs_dir orelse st.dir_path;
                imgs[j] = a.print("file://{s}/{s}.media/{s}", .{ base, sid, fname }) catch return error.OutOfMemory;
                continue;
            }
            const raw = try readMediaBytes(st, gpa, sid, fname);
            defer gpa.free(raw);
            const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
            const b64 = a.alloc(u8, enc_len) catch return error.OutOfMemory;
            _ = std.base64.standard.Encoder.encode(b64, raw);
            const mime = mimeFromFilename(fname);
            imgs[j] = a.print("data:{s};base64,{s}", .{ mime, b64 }) catch return error.OutOfMemory;
        }
        cloned[i].images = imgs;
    }

    return .{ .arena = arena, .nodes = cloned };
}

const ParsedDataUri = struct {
    ext: []const u8,
    b64: []const u8,
};

fn parseDataImageUri(uri: []const u8) ?ParsedDataUri {
    if (!std.mem.startsWith(u8, uri, "data:image/")) return null;
    const marker = ";base64,";
    const pos = std.mem.find(u8, uri, marker) orelse return null;
    const sub = uri["data:image/".len..pos];
    const b64 = std.mem.trim(u8, uri[pos + marker.len ..], " \t\r\n");
    if (b64.len == 0) return null;
    const ext: []const u8 = if (std.ascii.eqlIgnoreCase(sub, "png"))
        "png"
    else if (std.ascii.eqlIgnoreCase(sub, "jpeg") or std.ascii.eqlIgnoreCase(sub, "jpg"))
        "jpg"
    else if (std.ascii.eqlIgnoreCase(sub, "webp"))
        "webp"
    else if (std.ascii.eqlIgnoreCase(sub, "gif"))
        "gif"
    else
        "bin";
    return .{ .ext = ext, .b64 = b64 };
}

fn writeSidecarAtomic(
    gpa: Allocator,
    io: std.Io,
    dir_path: []const u8,
    sid: []const u8,
    filename: []const u8,
    bytes: []const u8,
) store.Error!void {
    const mdir = mediaDirPath(gpa, dir_path, sid) catch return error.OutOfMemory;
    defer gpa.free(mdir);
    std.Io.Dir.cwd().createDirPath(io, mdir) catch return error.IoFailed;

    const final_path = mediaFilePath(gpa, dir_path, sid, filename) catch return error.OutOfMemory;
    defer gpa.free(final_path);

    // Content-addressed dedup: skip write when identical SHA-256 file already exists.
    if (std.Io.Dir.cwd().openFile(io, final_path, .{ .mode = .read_only })) |existing| {
        existing.close(io);
        return;
    } else |err| {
        log.debug("writing new sidecar media file {s} ({t})", .{ filename, err });
    }

    const tmp_path = gpa.print("{s}.tmp", .{final_path}) catch return error.OutOfMemory;
    defer gpa.free(tmp_path);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = bytes }) catch return error.IoFailed;
    std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), final_path, io) catch return error.IoFailed;
}

fn resolveAbsDirAlloc(a: Allocator, io: std.Io, dir_path: []const u8) store.Error![]u8 {
    if (dir_path.len > 0 and dir_path[0] == '/') return a.dupe(u8, dir_path) catch return error.OutOfMemory;
    const cwd_z = std.process.currentPathAlloc(io, a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    const cwd = std.mem.sliceTo(cwd_z, 0);
    return a.print("{s}/{s}", .{ cwd, dir_path }) catch return error.OutOfMemory;
}

// ---- Unit tests ------------------------------------------------------------

test "Store media externalizes disk PNGs with sha256 dedup, resolves inline & file://, and cleans up on delete" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer gpa.free(tmp_path);

    var st = try store.Store.init(gpa, io, tmp_path);
    defer st.deinit();

    const sid = try st.createSession(tmp_path, "qwen4-35b-a3b", "You are tau.");
    defer gpa.free(sid);

    // 1x1 PNG data URI
    const png_uri = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    const imgs = [_][]const u8{ png_uri, png_uri };
    const n2 = try st.appendNode(sid, .{ .id = "", .kind = .user, .content = "look", .images = &imgs });
    defer gpa.free(n2);

    // JSONL must contain compact `media:<sha256>.png` refs, never raw base64.
    var lin = try st.linearizeHead(sid);
    defer lin.deinit();
    try std.testing.expectEqual(@as(usize, 2), lin.nodes[2].images.len);
    const ref0 = lin.nodes[2].images[0];
    const ref1 = lin.nodes[2].images[1];
    try std.testing.expect(isMediaRef(ref0));
    try std.testing.expectEqualStrings(ref0, ref1); // deduplicated by SHA-256

    // Direct byte read succeeds.
    const fname = mediaFilename(ref0).?;
    const raw = try readMediaBytes(&st, gpa, sid, fname);
    defer gpa.free(raw);
    try std.testing.expect(raw.len > 16);
    try std.testing.expectEqualStrings("\x89PNG", raw[0..4]);

    // Resolution to inline data URI round-trips identically.
    var res_inline = try resolveNodesForLlm(&st, gpa, sid, lin.nodes, .{});
    defer res_inline.deinit();
    try std.testing.expectEqualStrings(png_uri, res_inline.nodes[2].images[0]);

    // Resolution via `neutrino://media/<sha256>` uploader deduplicates identical images.
    const MockUploader = struct {
        calls: usize = 0,
        allow: bool = true,
        fn ensure(ctx: *anyopaque, _: Allocator, sha: []const u8, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return self.allow and sha.len == 64 and bytes.len > 16;
        }
    };
    var up: MockUploader = .{};
    var res_media = try resolveNodesForLlm(&st, gpa, sid, lin.nodes, .{
        .media_uploader = .{ .ctx = &up, .ensureFn = MockUploader.ensure },
    });
    defer res_media.deinit();
    try std.testing.expectEqual(@as(usize, 1), up.calls);
    try std.testing.expect(std.mem.startsWith(u8, res_media.nodes[2].images[0], "neutrino://media/"));
    try std.testing.expectEqualStrings(res_media.nodes[2].images[0], res_media.nodes[2].images[1]);

    // When uploader rejects, falls back transparently to inline data URI.
    var up_fail: MockUploader = .{ .allow = false };
    var res_fallback = try resolveNodesForLlm(&st, gpa, sid, lin.nodes, .{
        .media_uploader = .{ .ctx = &up_fail, .ensureFn = MockUploader.ensure },
    });
    defer res_fallback.deinit();
    try std.testing.expectEqualStrings(png_uri, res_fallback.nodes[2].images[0]);

    // Resolution to `file://` URI emits lightweight absolute path.
    var res_file = try resolveNodesForLlm(&st, gpa, sid, lin.nodes, .{ .prefer_file_url = true });
    defer res_file.deinit();
    try std.testing.expect(std.mem.startsWith(u8, res_file.nodes[2].images[0], "file:///"));
    try std.testing.expect(std.mem.endsWith(u8, res_file.nodes[2].images[0], fname));

    // Delete removes `<sid>.media/`.
    try st.deleteSession(sid);
    try std.testing.expectError(error.NodeNotFound, readMediaBytes(&st, gpa, sid, fname));
}

test "Store media keeps --private session images strictly in RAM with zero disk writes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try gpa.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer gpa.free(tmp_path);

    var st = try store.Store.init(gpa, io, tmp_path);
    defer st.deinit();

    const sid = try st.createSessionOpts(tmp_path, "qwen4-35b-a3b", "You are tau.", &.{}, true);
    defer gpa.free(sid);

    const png_uri = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    const imgs = [_][]const u8{png_uri};
    const n2 = try st.appendNode(sid, .{ .id = "", .kind = .tool, .tool_name = "gen", .call_id = "c1", .content = "ok", .images = &imgs });
    defer gpa.free(n2);

    var lin = try st.linearizeHead(sid);
    defer lin.deinit();
    const ref = lin.nodes[2].images[0];
    try std.testing.expect(isMediaRef(ref));

    // Zero files or directories written on disk.
    var dir = try std.Io.Dir.cwd().openDir(io, tmp_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    try std.testing.expect((try it.next(io)) == null);

    // Even when prefer_file_url=true, private sessions resolve strictly in-memory to data URI.
    var resolved = try resolveNodesForLlm(&st, gpa, sid, lin.nodes, .{ .prefer_file_url = true });
    defer resolved.deinit();
    try std.testing.expectEqualStrings(png_uri, resolved.nodes[2].images[0]);

    try st.deleteSession(sid);
}
