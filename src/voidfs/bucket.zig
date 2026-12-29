//! Bounded in-RAM file bucket, signed message logs, line slicing, and NFA grep helpers (`#20`).

const std = @import("std");
const protocol = @import("protocol");
const lisp = @import("lisp");

const Allocator = std.mem.Allocator;

/// Errors returned by `FileBucket` write/patch operations.
pub const BucketError = error{
    OutOfMemory,
    InvalidPath,
    NotFound,
    QuotaExceeded,
    OldTextNotFound,
    OldTextAmbiguous,
};

/// One in-RAM text file stored inside a `FileBucket`.
pub const RamFile = struct {
    name: []u8,
    data: []u8,
    rev: u64 = 1,

    /// Releases owned file name and bytes.
    pub fn deinit(self: *RamFile, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.data);
    }
};

/// Quota-bounded collection of in-RAM files supporting atomic CAS exact replacement.
pub const FileBucket = struct {
    max_files: usize,
    max_file_bytes: usize,
    max_total_bytes: usize,
    total_bytes: usize = 0,
    files: std.ArrayList(RamFile) = .empty,

    /// Releases all files stored in this bucket.
    pub fn deinit(self: *FileBucket, gpa: Allocator) void {
        for (self.files.items) |*f| f.deinit(gpa);
        self.files.deinit(gpa);
    }

    /// Finds the index of `name`, or returns `null`.
    pub fn find(self: *const FileBucket, name: []const u8) ?usize {
        for (self.files.items, 0..) |f, i| {
            if (std.mem.eql(u8, f.name, name)) return i;
        }
        return null;
    }

    /// Creates or replaces `name` with `data`, returning the updated revision number.
    pub fn writeOrReplace(self: *FileBucket, gpa: Allocator, name: []const u8, data: []const u8) BucketError!u64 {
        if (name.len == 0 or name.len > 96) return error.InvalidPath;
        if (data.len > self.max_file_bytes) return error.QuotaExceeded;
        if (self.find(name)) |idx| {
            const old_len = self.files.items[idx].data.len;
            if (self.total_bytes - old_len + data.len > self.max_total_bytes) return error.QuotaExceeded;
            const dup = try gpa.dupe(u8, data);
            gpa.free(self.files.items[idx].data);
            self.files.items[idx].data = dup;
            self.files.items[idx].rev += 1;
            self.total_bytes = self.total_bytes - old_len + data.len;
            return self.files.items[idx].rev;
        }
        if (self.files.items.len >= self.max_files) return error.QuotaExceeded;
        if (self.total_bytes + data.len > self.max_total_bytes) return error.QuotaExceeded;
        const name_dup = try gpa.dupe(u8, name);
        errdefer gpa.free(name_dup);
        const data_dup = try gpa.dupe(u8, data);
        errdefer gpa.free(data_dup);
        try self.files.append(gpa, .{ .name = name_dup, .data = data_dup, .rev = 1 });
        self.total_bytes += data.len;
        return 1;
    }

    /// Applies a unique exact text replacement to `name` under the caller's lock.
    pub fn patchExact(self: *FileBucket, gpa: Allocator, name: []const u8, old_text: []const u8, new_text: []const u8) BucketError!u64 {
        const idx = self.find(name) orelse return error.NotFound;
        const existing = self.files.items[idx].data;
        const first = std.mem.find(u8, existing, old_text) orelse return error.OldTextNotFound;
        if (std.mem.findPos(u8, existing, first + 1, old_text) != null) return error.OldTextAmbiguous;

        const new_len = existing.len - old_text.len + new_text.len;
        if (new_len > self.max_file_bytes) return error.QuotaExceeded;
        if (self.total_bytes - existing.len + new_len > self.max_total_bytes) return error.QuotaExceeded;

        const updated = try gpa.alloc(u8, new_len);
        @memcpy(updated[0..first], existing[0..first]);
        @memcpy(updated[first .. first + new_text.len], new_text);
        @memcpy(updated[first + new_text.len ..], existing[first + old_text.len ..]);
        gpa.free(existing);
        self.files.items[idx].data = updated;
        self.files.items[idx].rev += 1;
        self.total_bytes = self.total_bytes - existing.len + new_len;
        return self.files.items[idx].rev;
    }

    /// Removes `name` if present and reclaims its bytes from the quota.
    pub fn remove(self: *FileBucket, gpa: Allocator, name: []const u8) bool {
        const idx = self.find(name) orelse return false;
        var f = self.files.swapRemove(idx);
        self.total_bytes -|= f.data.len;
        f.deinit(gpa);
        return true;
    }

    /// Appends a compact directory listing for `prefix` into `out`.
    pub fn formatListing(self: *const FileBucket, gpa: Allocator, prefix: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
        try out.print(gpa, "# {s} ({d}/{d} files, {d}/{d} B)\n", .{
            prefix,
            self.files.items.len,
            self.max_files,
            self.total_bytes,
            self.max_total_bytes,
        });
        for (self.files.items) |f| {
            const lines = countLines(f.data);
            try out.print(gpa, "{s}/{s}  {d}B  {d}L  rev={d}\n", .{ prefix, f.name, f.data.len, lines, f.rev });
        }
    }
};

/// Daemon-signed append-only message used for `/void/agents/<id>/inbox` and `/void/groups/<gid>/board`.
pub const SignedMsg = struct {
    seq: u64,
    from: []u8,
    text: []u8,
    /// Optional model-only context note attached to a live steer (`#70`).
    note: ?[]u8 = null,
    /// Optional dictated UTF-8 byte spans inside `text` (`#85`).
    dictated: ?[]protocol.DictatedSpan = null,

    /// Releases owned sender ID, message text, optional note, and optional dictated spans.
    pub fn deinit(self: *SignedMsg, gpa: Allocator) void {
        gpa.free(self.from);
        gpa.free(self.text);
        if (self.note) |n| gpa.free(n);
        if (self.dictated) |d| gpa.free(d);
    }
};

/// Formats a list of signed messages as `[#seq from=sender] text`.
pub fn formatSignedMsgs(gpa: Allocator, msgs: []const SignedMsg) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (msgs) |m| {
        try out.print(gpa, "[#{d} from={s}] {s}\n", .{ m.seq, m.from, m.text });
    }
    return out.toOwnedSlice(gpa);
}

/// Greps every file in `bucket` using linear-time NFA regex `re`.
pub fn grepBucket(
    gpa: Allocator,
    re: *const lisp.regex.Regex,
    prefix: []const u8,
    bucket: *const FileBucket,
    out: *std.ArrayList(u8),
    hits: *usize,
    max_hits: usize,
) Allocator.Error!void {
    for (bucket.files.items) |f| {
        var line_no: usize = 1;
        var it = std.mem.splitScalar(u8, f.data, '\n');
        while (it.next()) |line| : (line_no += 1) {
            if (hits.* >= max_hits) return;
            if (re.find(line, 0) != null) {
                try out.print(gpa, "{s}/{s}:{d}: {s}\n", .{ prefix, f.name, line_no, line });
                hits.* += 1;
            }
        }
    }
}

/// Slices 1-based inclusive line range `[start_line..end_line_opt]` from `text`.
pub fn sliceLines(gpa: Allocator, text: []const u8, start_line: usize, end_line_opt: ?usize) Allocator.Error![]u8 {
    const start_1 = @max(start_line, 1);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var line_no: usize = 1;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| : (line_no += 1) {
        if (line_no < start_1) continue;
        if (end_line_opt) |en| {
            if (line_no > en) break;
        }
        if (out.items.len > 0) try out.append(gpa, '\n');
        try out.appendSlice(gpa, line);
    }
    return out.toOwnedSlice(gpa);
}

/// Returns true if `raw_path` targets the `/void/` namespace (absolute or alias).
pub fn isVoidPath(raw_path: []const u8) bool {
    return std.mem.eql(u8, raw_path, "/void") or
        std.mem.startsWith(u8, raw_path, "/void/") or
        std.mem.startsWith(u8, raw_path, "scratch/") or
        std.mem.eql(u8, raw_path, "scratch") or
        (raw_path.len >= 2 and (raw_path[0] == '@' or raw_path[0] == '#'));
}

/// Normalizes an absolute `/void/...` or short alias (`scratch/...`, `@id/...`, `#gid/...`)
/// and rejects path traversal (`..`), NUL bytes, or paths exceeding 128 bytes.
pub fn normalizePath(gpa: Allocator, raw_path: []const u8) (Allocator.Error || error{InvalidPath})![]u8 {
    if (raw_path.len == 0 or raw_path.len > 128) return error.InvalidPath;
    for (raw_path) |ch| {
        if (ch == 0) return error.InvalidPath;
    }

    const expanded = if (std.mem.eql(u8, raw_path, "/void") or std.mem.eql(u8, raw_path, "/void/"))
        try gpa.dupe(u8, "/void")
    else if (std.mem.eql(u8, raw_path, "/void/scratch") or std.mem.eql(u8, raw_path, "/void/scratch/"))
        try gpa.dupe(u8, "/void/self/scratch")
    else if (std.mem.startsWith(u8, raw_path, "/void/scratch/"))
        try gpa.print("/void/self/scratch/{s}", .{trimTrailingSlash(raw_path["/void/scratch/".len..])})
    else if (std.mem.startsWith(u8, raw_path, "/void/"))
        try gpa.dupe(u8, trimTrailingSlash(raw_path))
    else if (std.mem.eql(u8, raw_path, "scratch") or std.mem.eql(u8, raw_path, "scratch/"))
        try gpa.dupe(u8, "/void/self/scratch")
    else if (std.mem.startsWith(u8, raw_path, "scratch/"))
        try gpa.print("/void/self/{s}", .{trimTrailingSlash(raw_path)})
    else if (raw_path[0] == '@')
        try gpa.print("/void/agents/{s}", .{trimTrailingSlash(raw_path[1..])})
    else if (raw_path[0] == '#')
        try gpa.print("/void/groups/{s}", .{trimTrailingSlash(raw_path[1..])})
    else
        return error.InvalidPath;
    errdefer gpa.free(expanded);

    if (expanded.len > 128) return error.InvalidPath;
    var segs = std.mem.splitScalar(u8, expanded[1..], '/');
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return error.InvalidPath;
    }
    return expanded;
}

fn trimTrailingSlash(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 1 and s[end - 1] == '/') end -= 1;
    return s[0..end];
}

/// Result returned by `edit` / `write` indicating the updated revision.
pub const WriteOutcome = struct {
    normalized_path: []u8,
    rev: u64,
    bytes: usize,

    /// Frees owned path string.
    pub fn deinit(self: *WriteOutcome, gpa: Allocator) void {
        gpa.free(self.normalized_path);
    }
};

/// Counts lines in `text`.
pub fn countLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    var n: usize = 1;
    for (text) |c| {
        if (c == '\n') n += 1;
    }
    return n;
}
