//! What is known of a drawing: its size, the one it should have had when there was no room for it,
//! its model and its seed. tau-imagine keeps that with each version; it is asked for when one looks
//! at the picture.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_entry = @import("chat_entry.zig");
const chat_stream = @import("chat_stream.zig");

const Allocator = std.mem.Allocator;
const Queue = std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));
const log = std.log.scoped(.chat);

/// The numbers of the versions that a tool of tau-imagine says it made, in their order.
pub fn versionsIn(said: []const u8) chat_entry.Versions {
    var out: chat_entry.Versions = @splat(0);
    var n: usize = 0;
    var at: usize = 0;
    while (n < out.len) : (n += 1) {
        const mark = for ([_][]const u8{ "saved iteration ", "saved as iteration " }) |m| {
            if (std.mem.findPos(u8, said, at, m)) |i| break i + m.len;
        } else break;
        const end = std.mem.findNonePos(u8, said, mark, "0123456789") orelse said.len;
        out[n] = std.fmt.parseInt(u32, said[mark..end], 10) catch 0;
        at = end;
    }
    return out;
}

/// The number of the version `img` shows, in the entry `e`. `null` for a picture nobody drew here.
pub fn versionOf(e: *const chat_entry.ChatEntry, img: *const chat_entry.EntryImage) ?u32 {
    if (std.mem.cutPrefix(u8, img.src, "artifact:iters/iter_")) |rest| {
        return std.fmt.parseInt(u32, rest[0 .. std.mem.findScalar(u8, rest, '.') orelse rest.len], 10) catch null;
    }
    if (img.block >= e.blocks.items.len) return null;
    const call = e.blocks.items[img.block].call orelse return null;
    if (img.index >= call.versions.len or call.versions[img.index] == 0) return null;
    return call.versions[img.index];
}

/// The facts of one version, in words.
pub const Facts = struct {
    /// The session it is in: the same number is another picture elsewhere.
    ticket: u64 = 0,
    version: u32 = 0,
    buf: [200]u8 = undefined,
    len: usize = 0,
    /// Where the size ends, and the model.
    size_end: usize = 0,
    model_end: usize = 0,

    /// `2368 by 1328, reduced from 2752 by 1552, fast-one, seed 7`; empty when nothing is known.
    pub fn text(self: *const Facts) []const u8 {
        return self.buf[0..self.len];
    }

    /// As much of it as `room` columns hold: the seed goes first, then the model.
    pub fn within(self: *const Facts, room: usize) []const u8 {
        for ([_]usize{ self.len, self.model_end }) |end| if (tui.unicode.displayWidth(self.buf[0..end]) <= room) return self.buf[0..end];
        return tui.unicode.truncateToWidth(self.size(), room).slice;
    }

    /// Only the size, and what it was reduced from.
    pub fn size(self: *const Facts) []const u8 {
        return self.buf[0..self.size_end];
    }

    /// Reads the record of a version. Whatever is not in it is not said.
    fn read(self: *Facts, gpa: Allocator, record: []const u8) void {
        const Size = struct { w: u32 = 0, h: u32 = 0 };
        const Record = struct { w: u32 = 0, h: u32 = 0, asked: ?Size = null, model: ?[]const u8 = null, seed: ?i64 = null };
        const p = std.json.parseFromSlice(Record, gpa, record, .{ .ignore_unknown_fields = true }) catch |err| return log.debug("a version is not described: {t}", .{err});
        defer p.deinit();
        var w: std.Io.Writer = .fixed(&self.buf);
        self.write(&w, p.value) catch |err| log.debug("the facts of a picture are cut: {t}", .{err});
        self.len = w.end;
    }

    fn write(self: *Facts, w: *std.Io.Writer, r: anytype) std.Io.Writer.Error!void {
        if (r.w > 0 and r.h > 0) {
            try w.print("{d} by {d}", .{ r.w, r.h });
            if (r.asked) |a| if (a.w > 0 and a.h > 0 and @as(u64, a.w) * a.h > @as(u64, r.w) * r.h) try w.print(", reduced from {d} by {d}", .{ a.w, a.h });
        }
        self.size_end = w.end;
        if (r.model) |m| if (m.len > 0) try w.print("{s}{s}", .{ if (w.end > 0) ", " else "", tui.unicode.truncateToWidth(m, 60).slice });
        self.model_end = w.end;
        if (r.seed) |s| if (s >= 0) try w.print("{s}seed {d}", .{ if (w.end > 0) ", " else "", s });
    }
};

/// Asks for the record of the version `version`. Takes ownership of `session_path`.
pub fn worker(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, session_path: []u8, ticket: u64, version: u32, queue: *Queue) void {
    defer gpa.free(session_path);
    const path = gpa.print("{s}/artifacts/iters/iter_{d:0>2}.json", .{ session_path, version }) catch return;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, endpoint, "GET", path, null) catch |err| return log.debug("a version is not described: {t}", .{err});
    defer resp.deinit(gpa);
    // A session from before the records has none.
    if (resp.status != 200) return;
    var out: Facts = .{ .ticket = ticket, .version = version };
    out.read(gpa, resp.body);
    queue.putOneUncancelable(io, .{ .custom = .{ .facts = out } }) catch |err| log.debug("the facts of a picture came too late: {t}", .{err});
}

test "a version is found from what the tool said, and its record told in one line" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(chat_entry.Versions{ 3, 14, 0, 0, 0, 0, 0, 0 }, versionsIn(
        \\saved iteration 3 (iters/iter_03.png, model=m, 2368x1328, tier=full, seed=7) (brought down from 2752x1552 to 2368x1328 to fit edit limit) — image attached
        \\saved iteration 14 (iters/iter_14.png, model=m, 1024x1024, tier=draft, seed=8) — image attached
    ));
    try std.testing.expectEqual(5, versionsIn("refined source '4' -> saved as iteration 5 and final.png (8x8, denoise=0.30)")[0]);
    try std.testing.expectEqual(0, versionsIn("error: no room")[0]);

    var e: chat_entry.ChatEntry = .{ .role = .assistant };
    defer e.deinit(gpa);
    try e.startTool(gpa, try .init(gpa, "c1", "edit_image", "{\"source\":\"0\"}", .image), 0);
    try e.endTool(gpa, "c1", "saved iteration 3 (…)\nsaved iteration 4 (…)", 0, 9);
    _ = try e.drawingPlace(gpa, "c1", 1);
    try e.awaitImage(gpa, "artifact:iters/iter_12.png");
    try e.awaitImage(gpa, "artifact:final.png");
    try std.testing.expectEqual(4, versionOf(&e, &e.images.items[0]));
    try std.testing.expectEqual(12, versionOf(&e, &e.images.items[1]));

    for ([_][2][]const u8{
        .{ "{\"n\":3,\"w\":2368,\"h\":1328,\"asked\":{\"w\":2752,\"h\":1552},\"size_why\":\"fits\",\"model\":\"fast-one\",\"seed\":7}", "2368 by 1328, reduced from 2752 by 1552, fast-one, seed 7" },
        .{ "{\"w\":1024,\"h\":1024,\"asked\":{\"w\":1024,\"h\":1024},\"seed\":-1}", "1024 by 1024" },
        .{ "{\"model\":\"fast-one\"}", "fast-one" },
        .{ "not a record", "" },
    }) |c| {
        var f: Facts = .{ .version = @intFromBool(std.mem.find(u8, c[1], "reduced") != null) };
        f.read(gpa, c[0]);
        try std.testing.expectEqualStrings(c[1], f.text());
        try std.testing.expectEqualStrings(c[1], f.within(99));
        if (f.version == 1) try std.testing.expectEqualStrings("2368 by 1328, reduced from 2752 by 1552", f.within(45));
    }
}
