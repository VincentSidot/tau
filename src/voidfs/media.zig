//! Refcounted in-RAM `MediaStore` for first-class multimodal `ImageRef` blobs (`#20`).
//! Supports zero-copy sharing across `/void/self/media/`, `/void/agents/<id>/media/`,
//! and `/void/groups/<gid>/media/`, CoW fork cloning, and bounded LRU eviction.

const std = @import("std");
const protocol = @import("protocol");
const lisp = @import("lisp");

const Allocator = std.mem.Allocator;

/// Default session-wide RAM budget for `/void/**/media/` (32 MiB).
pub const default_max_media_bytes: usize = 32 << 20;
/// Maximum size of a single stored media blob (16 MiB).
pub const default_max_blob_bytes: usize = 16 << 20;

/// Errors returned by `MediaStore` operations.
pub const Error = error{
    OutOfMemory,
    QuotaExceeded,
    NotFound,
    InvalidPath,
};

/// Refcounted binary image blob stored in RAM.
pub const Blob = struct {
    refcount: u32 = 1,
    id: []u8,
    mime: []u8,
    width: u32 = 0,
    height: u32 = 0,
    data: []u8,

    fn destroy(self: *Blob, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.mime);
        gpa.free(self.data);
        gpa.destroy(self);
    }
};

const PathEntry = struct {
    path: []u8,
    blob: *Blob,
    last_touch: u64,
};

/// Bounded in-RAM media store with refcounted zero-copy sharing and LRU eviction.
pub const MediaStore = struct {
    gpa: Allocator,
    max_total_bytes: usize,
    max_blob_bytes: usize,
    total_blob_bytes: usize = 0,
    next_id: u64 = 1,
    clock: u64 = 1,
    entries: std.ArrayList(PathEntry) = .empty,

    /// Initializes a `MediaStore` with the given byte ceilings.
    pub fn init(gpa: Allocator, max_total_bytes: usize, max_blob_bytes: usize) MediaStore {
        return .{
            .gpa = gpa,
            .max_total_bytes = max_total_bytes,
            .max_blob_bytes = max_blob_bytes,
        };
    }

    /// Releases all path entries and decrements refcounts on all blobs.
    pub fn deinit(self: *MediaStore) void {
        for (self.entries.items) |e| {
            self.gpa.free(e.path);
            self.releaseBlob(e.blob);
        }
        self.entries.deinit(self.gpa);
    }

    /// Stores `bytes` at logical `path`, sniffing PNG/JPEG dimensions when available.
    pub fn putBytes(self: *MediaStore, path: []const u8, mime_opt: ?[]const u8, data: []const u8) Error!lisp.ImageRef {
        if (path.len == 0 or path.len > 128) return error.InvalidPath;
        if (data.len > self.max_blob_bytes or data.len > self.max_total_bytes) return error.QuotaExceeded;

        // If replacing an existing path, drop old link first so quota reflects reality.
        _ = self.remove(path);

        // Evict oldest single-ref entries while total bytes would exceed ceiling.
        while (self.total_blob_bytes + data.len > self.max_total_bytes) {
            if (!self.evictOldest()) return error.QuotaExceeded;
        }

        const sniff = sniffImage(data);
        const mime_str = mime_opt orelse sniff.mime;
        const id_str = try self.gpa.print("m-{d}", .{self.next_id});
        errdefer self.gpa.free(id_str);
        self.next_id += 1;

        const mime_dup = try self.gpa.dupe(u8, mime_str);
        errdefer self.gpa.free(mime_dup);
        const data_dup = try self.gpa.dupe(u8, data);
        errdefer self.gpa.free(data_dup);

        const blob = try self.gpa.create(Blob);
        blob.* = .{
            .refcount = 1,
            .id = id_str,
            .mime = mime_dup,
            .width = sniff.width,
            .height = sniff.height,
            .data = data_dup,
        };
        errdefer blob.destroy(self.gpa);

        const path_dup = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(path_dup);

        try self.entries.append(self.gpa, .{
            .path = path_dup,
            .blob = blob,
            .last_touch = self.tick(),
        });
        self.total_blob_bytes += data.len;
        return makeRef(path_dup, blob);
    }

    /// Creates a zero-copy alias at `dst_path` pointing to the same refcounted blob as `src_path`.
    pub fn sharePath(self: *MediaStore, src_path: []const u8, dst_path: []const u8) Error!lisp.ImageRef {
        if (dst_path.len == 0 or dst_path.len > 128) return error.InvalidPath;
        const src_idx = self.findIndex(src_path) orelse return error.NotFound;
        const blob = self.entries.items[src_idx].blob;
        if (std.mem.eql(u8, src_path, dst_path)) {
            self.entries.items[src_idx].last_touch = self.tick();
            return makeRef(self.entries.items[src_idx].path, blob);
        }
        blob.refcount += 1;
        errdefer self.releaseBlob(blob);

        _ = self.remove(dst_path);
        const dst_dup = try self.gpa.dupe(u8, dst_path);
        errdefer self.gpa.free(dst_dup);
        try self.entries.append(self.gpa, .{
            .path = dst_dup,
            .blob = blob,
            .last_touch = self.tick(),
        });
        return makeRef(dst_dup, blob);
    }

    /// Looks up a blob by logical path and updates its LRU timestamp.
    pub fn get(self: *MediaStore, path: []const u8) ?*const Blob {
        const idx = self.findIndex(path) orelse return null;
        self.entries.items[idx].last_touch = self.tick();
        return self.entries.items[idx].blob;
    }

    /// Returns an `ImageRef` for `path`, or `null` if not found.
    pub fn getRef(self: *MediaStore, path: []const u8) ?lisp.ImageRef {
        const idx = self.findIndex(path) orelse return null;
        self.entries.items[idx].last_touch = self.tick();
        return makeRef(self.entries.items[idx].path, self.entries.items[idx].blob);
    }

    /// Removes `path` from the store, freeing the underlying blob when refcount reaches 0.
    pub fn remove(self: *MediaStore, path: []const u8) bool {
        const idx = self.findIndex(path) orelse return false;
        const entry = self.entries.swapRemove(idx);
        self.gpa.free(entry.path);
        self.releaseBlob(entry.blob);
        return true;
    }

    /// Zero-copy CoW clone of entries under `src_prefix` into `dst_prefix` (for agent forks).
    pub fn clonePrefixCow(self: *MediaStore, src_prefix: []const u8, dst_prefix: []const u8) Error!usize {
        var matched: std.ArrayList(struct { suffix: []u8, blob: *Blob }) = .empty;
        errdefer {
            for (matched.items) |m| self.gpa.free(m.suffix);
            matched.deinit(self.gpa);
        }
        for (self.entries.items) |e| {
            if (std.mem.startsWith(u8, e.path, src_prefix)) {
                const suf = try self.gpa.dupe(u8, e.path[src_prefix.len..]);
                errdefer self.gpa.free(suf);
                try matched.append(self.gpa, .{ .suffix = suf, .blob = e.blob });
            }
        }
        var count: usize = 0;
        for (matched.items) |m| {
            defer self.gpa.free(m.suffix);
            const dst = try self.gpa.print("{s}{s}", .{ dst_prefix, m.suffix });
            errdefer self.gpa.free(dst);
            if (dst.len > 128) {
                self.gpa.free(dst);
                continue;
            }
            m.blob.refcount += 1;
            errdefer self.releaseBlob(m.blob);
            try self.entries.append(self.gpa, .{
                .path = dst,
                .blob = m.blob,
                .last_touch = self.tick(),
            });
            count += 1;
        }
        matched.deinit(self.gpa);
        return count;
    }

    /// Lists all media paths starting with `prefix` formatted into `out`.
    pub fn listPrefix(self: *const MediaStore, gpa: Allocator, prefix: []const u8, out: *std.ArrayList(u8)) Allocator.Error!usize {
        var n: usize = 0;
        for (self.entries.items) |e| {
            if (!std.mem.startsWith(u8, e.path, prefix)) continue;
            try out.print(gpa, "{s}  {d}x{d}  {s}  {d}B  id={s}\n", .{
                e.path,
                e.blob.width,
                e.blob.height,
                e.blob.mime,
                e.blob.data.len,
                e.blob.id,
            });
            n += 1;
        }
        return n;
    }

    fn findIndex(self: *const MediaStore, path: []const u8) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.path, path)) return i;
        }
        return null;
    }

    fn tick(self: *MediaStore) u64 {
        self.clock += 1;
        return self.clock;
    }

    fn releaseBlob(self: *MediaStore, blob: *Blob) void {
        if (blob.refcount <= 1) {
            self.total_blob_bytes -|= blob.data.len;
            blob.destroy(self.gpa);
        } else {
            blob.refcount -= 1;
        }
    }

    fn evictOldest(self: *MediaStore) bool {
        if (self.entries.items.len == 0) return false;
        var oldest_idx: ?usize = null;
        var oldest_ts: u64 = std.math.maxInt(u64);
        // Prefer evicting blobs whose refcount is 1 (actually reclaims bytes immediately).
        for (self.entries.items, 0..) |e, i| {
            if (e.blob.refcount == 1 and e.last_touch < oldest_ts) {
                oldest_ts = e.last_touch;
                oldest_idx = i;
            }
        }
        const idx = oldest_idx orelse blk: {
            var any_idx: usize = 0;
            var any_ts: u64 = self.entries.items[0].last_touch;
            for (self.entries.items[1..], 1..) |e, i| {
                if (e.last_touch < any_ts) {
                    any_ts = e.last_touch;
                    any_idx = i;
                }
            }
            break :blk any_idx;
        };
        const removed = self.entries.swapRemove(idx);
        self.gpa.free(removed.path);
        self.releaseBlob(removed.blob);
        return true;
    }
};

fn makeRef(path: []const u8, blob: *const Blob) lisp.ImageRef {
    return .{
        .id = blob.id,
        .path = path,
        .mime = blob.mime,
        .width = blob.width,
        .height = blob.height,
        .bytes = blob.data.len,
    };
}

const Sniff = struct { mime: []const u8, width: u32, height: u32 };

fn sniffImage(data: []const u8) Sniff {
    if (protocol.png_meta.hasSignature(data)) {
        if (protocol.png_meta.parsePngInfo(data)) |info| {
            return .{ .mime = "image/png", .width = info.width, .height = info.height };
        } else |_| {
            return .{ .mime = "image/png", .width = 0, .height = 0 };
        }
    }
    if (data.len >= 3 and data[0] == 0xFF and data[1] == 0xD8 and data[2] == 0xFF) {
        return .{ .mime = "image/jpeg", .width = 0, .height = 0 };
    }
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) {
        return .{ .mime = "image/webp", .width = 0, .height = 0 };
    }
    return .{ .mime = "application/octet-stream", .width = 0, .height = 0 };
}

test "MediaStore supports zero-copy sharing, PNG header sniffing, CoW fork clone, and LRU eviction" {
    const gpa = std.testing.allocator;
    var ms = MediaStore.init(gpa, 128, 128);
    defer ms.deinit();

    var png: [32]u8 = @splat(0);
    @memcpy(png[0..8], &[_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A });
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], 640, .big);
    std.mem.writeInt(u32, png[20..24], 480, .big);

    const ref1 = try ms.putBytes("/void/agents/main/media/shot.png", null, &png);
    try std.testing.expectEqual(@as(u32, 640), ref1.width);
    try std.testing.expectEqual(@as(u32, 480), ref1.height);
    try std.testing.expectEqualStrings("image/png", ref1.mime);
    try std.testing.expectEqual(@as(usize, 32), ms.total_blob_bytes);

    // Zero-copy share does NOT increase total_blob_bytes.
    _ = try ms.sharePath("/void/agents/main/media/shot.png", "/void/groups/g1/media/shot.png");
    try std.testing.expectEqual(@as(usize, 32), ms.total_blob_bytes);

    // CoW fork clone bumps refcount with 0 extra blob bytes.
    const cloned = try ms.clonePrefixCow("/void/agents/main/media/", "/void/agents/a1/media/");
    try std.testing.expectEqual(@as(usize, 1), cloned);
    try std.testing.expectEqual(@as(usize, 32), ms.total_blob_bytes);

    // Removing original keeps shared copies alive.
    try std.testing.expect(ms.remove("/void/agents/main/media/shot.png"));
    try std.testing.expect(ms.get("/void/groups/g1/media/shot.png") != null);

    // Adding a large blob evicts oldest entries cleanly without leaking.
    var big: [100]u8 = @splat(1);
    _ = try ms.putBytes("/void/agents/main/media/big.bin", null, &big);
    try std.testing.expect(ms.total_blob_bytes <= 128);
}
