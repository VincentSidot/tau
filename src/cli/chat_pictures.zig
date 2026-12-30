//! The pictures of a conversation: a drawing while it appears, then as it was kept, and those
//! of an old session. Fetched and shrunk by workers, never by the interface.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_entry = @import("chat_entry.zig");
const chat_stream = @import("chat_stream.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Queue = std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));

/// Longest side sent to the terminal: more is lost in the cells, and slow far away.
pub const max_side = 768;
/// Longest side drawn with characters when one looks at a picture alone.
const alone_side = 2048;
/// Longest side of what is drawn with characters when the terminal shows no picture.
const mosaic_side = 96;
const max_file = 64 << 20;
/// Pictures of an old session that are fetched when it opens, the latest first.
const max_old = 24;

/// A picture ready to be shown.
pub const Picture = struct {
    png: []u8,
    w: u32,
    h: u32,
    mosaic: ?protocol.png.RgbImage = null,

    /// Errors of a file that cannot be shown.
    pub const Error = protocol.png.Error;

    /// Copies a file, smaller when it is large.
    pub fn fromFile(gpa: Allocator, bytes: []const u8) Error!Picture {
        const info = protocol.png_meta.parsePngInfo(bytes) catch return error.InvalidPng;
        var full = protocol.png.decodeRgb(gpa, bytes) catch |err| switch (err) {
            // The terminal may read what we do not (a palette, 16 bits).
            error.UnsupportedFormat => return .{ .png = try gpa.dupe(u8, bytes), .w = info.width, .h = info.height },
            else => return err,
        };
        defer full.deinit(gpa);
        var mosaic = try protocol.png.shrink(gpa, full, mosaic_side);
        errdefer mosaic.deinit(gpa);
        if (@max(full.width, full.height) <= max_side) {
            return .{ .png = try gpa.dupe(u8, bytes), .w = full.width, .h = full.height, .mosaic = mosaic };
        }
        var small = try protocol.png.shrink(gpa, full, max_side);
        defer small.deinit(gpa);
        return .{ .png = try protocol.png.encodeRgb(gpa, small), .w = small.width, .h = small.height, .mosaic = mosaic };
    }

    /// Releases the file and its small copy.
    pub fn deinit(self: *Picture, gpa: Allocator) void {
        gpa.free(self.png);
        if (self.mosaic) |*m| m.deinit(gpa);
    }
};

/// A picture that arrived. It goes to its place: the drawing `index` of the action `call_id`,
/// or what waits for `src`.
pub const Arrival = struct {
    call_id: []u8,
    index: u32 = 0,
    src: []u8,
    /// Nothing more comes from this action.
    last: bool = true,
    /// `null` when it cannot be shown.
    picture: ?Picture,

    /// Releases all of it.
    pub fn deinit(self: *Arrival, gpa: Allocator) void {
        gpa.free(self.call_id);
        gpa.free(self.src);
        if (self.picture) |*p| p.deinit(gpa);
    }
};

/// A picture that someone looks at alone: all of it is wanted.
pub const Want = struct {
    ticket: u64,
    /// Path of the session, and where it keeps the picture. Without them it is `file`.
    path: []u8 = &.{},
    src: []u8 = &.{},
    file: []u8 = &.{},
    /// Longest side that is of use.
    most: u32 = std.math.maxInt(u32),
    /// Its colors are wanted, for a terminal that shows no picture.
    pixels: bool = false,

    /// Releases what it names.
    pub fn deinit(self: *Want, gpa: Allocator) void {
        gpa.free(self.path);
        gpa.free(self.src);
        gpa.free(self.file);
    }
};

/// All of a picture.
pub const Full = struct {
    ticket: u64,
    png: []u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    pixels: ?protocol.png.RgbImage = null,

    /// Releases it.
    pub fn deinit(self: *Full, gpa: Allocator) void {
        gpa.free(self.png);
        if (self.pixels) |*p| p.deinit(gpa);
    }

    fn of(gpa: Allocator, want: Want, bytes: []const u8) Picture.Error!Full {
        const info = protocol.png_meta.parsePngInfo(bytes) catch return error.InvalidPng;
        const large = @max(info.width, info.height) > want.most;
        if (!want.pixels and !large) return .{ .ticket = want.ticket, .png = try gpa.dupe(u8, bytes), .w = info.width, .h = info.height };
        var img = try protocol.png.decodeRgb(gpa, bytes);
        errdefer img.deinit(gpa);
        const most = @min(want.most, if (want.pixels) @as(u32, alone_side) else want.most);
        if (@max(img.width, img.height) > most) {
            const small = try protocol.png.shrink(gpa, img, most);
            img.deinit(gpa);
            img = small;
        }
        if (want.pixels) return .{ .ticket = want.ticket, .w = info.width, .h = info.height, .pixels = img };
        const png = try protocol.png.encodeRgb(gpa, img);
        defer img.deinit(gpa);
        return .{ .ticket = want.ticket, .png = png, .w = img.width, .h = img.height };
    }
};

/// Brings all of a picture. Takes ownership of `want`.
pub fn fullWorker(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, want: Want, queue: *Queue) void {
    var own = want;
    defer own.deinit(gpa);
    if (own.src.len > 0) own.file = fetchFile(gpa, io, endpoint, own.path, own.src) orelse return;
    var full = Full.of(gpa, own, own.file) catch |err| return log.debug("a picture stays small: {t}", .{err});
    queue.putOneUncancelable(io, .{ .custom = .{ .full_picture = full } }) catch full.deinit(gpa);
}

/// How far the drawing under way is.
pub const Progress = struct {
    stage: Stage = .denoise,
    part: Part = .none,
    done: u64 = 0,
    total: u64 = 0,
    unit_buf: [16]u8 = @splat(0),
    unit_len: u8 = 0,
    cached: bool = false,
    step: u32 = 0,
    steps: u32 = 0,
    image: u32 = 0,
    images: u32 = 1,

    /// What the card does for it.
    pub const Stage = enum { queued, waiting, encode, denoise, decode };
    /// Sub-part of an `image_stage` event (`#127` / `neutrino#209`).
    pub const Part = enum { none, vae, text, weights };

    /// Reads an `image_stage` or an `image_step` event.
    pub fn fromEvent(ev: protocol.TurnEvent) Progress {
        var out: Progress = .{
            .stage = std.meta.stringToEnum(Stage, ev.stage orelse "") orelse .denoise,
            .part = if (ev.part) |p| (std.meta.stringToEnum(Part, p) orelse .none) else .none,
            .done = ev.done orelse 0,
            .total = ev.total orelse 0,
            .cached = if (ev.cached) |c| switch (c) {
                .flag => |b| b,
                .tokens => false,
            } else false,
            .step = if (ev.step) |v| switch (v) {
                .num => |n| n,
                .kind => 0,
            } else 0,
            .steps = ev.steps orelse 0,
            .image = ev.image orelse 0,
            .images = ev.images orelse 1,
        };
        if (ev.unit) |u| {
            const n = @min(u.len, out.unit_buf.len);
            @memcpy(out.unit_buf[0..n], u[0..n]);
            out.unit_len = @intCast(n);
        }
        return out;
    }

    fn unitSlice(self: *const Progress) []const u8 {
        return self.unit_buf[0..self.unit_len];
    }

    /// In a few words, for the strip (`#127`: `VAE encode`, `Text encoder`, `Diffusion`, `VAE decode`).
    pub fn words(self: Progress, buf: []u8) []const u8 {
        var of: [32]u8 = undefined;
        const which = if (self.images > 1) std.mem.print(&of, "picture {d} of {d}, ", .{ self.image + 1, self.images }) catch "" else "";
        const unit = self.unitSlice();

        switch (self.stage) {
            .queued => return std.mem.print(buf, "{s}waits for its turn", .{which}) catch "",
            .waiting => return std.mem.print(buf, "{s}waits for room on the card", .{which}) catch "",
            .encode => {
                const name: []const u8 = if (self.part == .vae) "VAE encode" else "Text encoder";
                return formatPartProgress(buf, which, name, self.done, self.total, unit, self.cached);
            },
            .denoise => {
                if (self.steps > 0) {
                    return std.mem.print(buf, "{s}Diffusion, step {d} of {d}", .{ which, self.step, self.steps }) catch "";
                }
                if (self.part == .weights) {
                    return formatPartProgress(buf, which, "Diffusion, loading", self.done, self.total, unit, false);
                }
                return formatPartProgress(buf, which, "Diffusion", self.done, self.total, unit, self.cached);
            },
            .decode => {
                return formatPartProgress(buf, which, "VAE decode", self.done, self.total, unit, self.cached);
            },
        }
    }

    fn formatPartProgress(buf: []u8, which: []const u8, name: []const u8, done: u64, total: u64, unit: []const u8, cached: bool) []const u8 {
        if (cached) return std.mem.print(buf, "{s}{s}, cached", .{ which, name }) catch "";
        if (total > 0) {
            if (unit.len > 0) return std.mem.print(buf, "{s}{s} {d}/{d} {s}", .{ which, name, done, total, unit }) catch "";
            return std.mem.print(buf, "{s}{s} {d}/{d}", .{ which, name, done, total }) catch "";
        }
        return std.mem.print(buf, "{s}{s}", .{ which, name }) catch "";
    }
};

/// Sends the preview of a drawing that is being made.
pub fn sendPreview(gpa: Allocator, io: std.Io, queue: *Queue, ev: protocol.TurnEvent) void {
    const raw = (ev.preview orelse return).b64;
    const b64 = raw[if (std.mem.find(u8, raw, ";base64,")) |i| i + ";base64,".len else 0..];
    const decoder = std.base64.standard.Decoder;
    const len = decoder.calcSizeForSlice(b64) catch return;
    if (len == 0 or len > 4 << 20) return;
    const bytes = gpa.alloc(u8, len) catch return;
    defer gpa.free(bytes);
    decoder.decode(bytes, b64) catch return;
    var picture = Picture.fromFile(gpa, bytes) catch |err| return log.debug("preview skipped: {t}", .{err});
    send(gpa, io, queue, .{ .call_id = ev.call_id orelse "", .index = ev.image orelse 0 }, picture) catch picture.deinit(gpa);
}

/// Fetches a picture that is finished while the others of its group are still being drawn. Returns
/// the name the session gives it, when it could be read.
pub fn sendDone(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, session_path: []const u8, queue: *Queue, ev: protocol.TurnEvent) ?[]const u8 {
    const src = ev.media orelse return null;
    const index = ev.image orelse 0;
    var picture = fetch(gpa, io, endpoint, session_path, src) orelse return null;
    send(gpa, io, queue, .{ .call_id = ev.call_id orelse "", .index = index, .src = src, .last = index + 1 >= ev.images orelse 1 }, picture) catch {
        picture.deinit(gpa);
        return null;
    };
    return src;
}

/// Fetches what the action `call_id` drew, as the session keeps it, but for those already `sent`.
pub fn sendDrawn(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, session_path: []const u8, call_id: []const u8, sent: []const []const u8, queue: *Queue) void {
    if (call_id.len == 0) return;
    var resp = http.requestJsonLimited(gpa, io, endpoint, "GET", session_path, null, max_file) catch return;
    defer resp.deinit(gpa);
    if (resp.status != 200) return;
    const Nodes = struct {
        nodes: []const struct { call_id: ?[]const u8 = null, images: []const []const u8 = &.{} } = &.{},
    };
    const parsed = std.json.parseFromSlice(Nodes, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    const nodes = parsed.value.nodes;
    var i = nodes.len;
    while (i > 0) {
        i -= 1;
        if (!std.mem.eql(u8, nodes[i].call_id orelse "", call_id) or nodes[i].images.len == 0) continue;
        next: for (nodes[i].images, 0..) |src, n| {
            for (sent) |s| if (std.mem.eql(u8, s, src)) continue :next;
            var picture = fetch(gpa, io, endpoint, session_path, src) orelse continue;
            send(gpa, io, queue, .{ .call_id = call_id, .index = @intCast(n), .src = src }, picture) catch picture.deinit(gpa);
        }
        return;
    }
}

/// Fetches the picture that was kept in the end, as `chat_imagine.keptPicture` names it.
pub fn sendKept(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, session_path: []const u8, call_id: []const u8, src: []const u8, queue: *Queue) void {
    var picture = fetch(gpa, io, endpoint, session_path, src) orelse return;
    send(gpa, io, queue, .{ .call_id = call_id, .src = src }, picture) catch picture.deinit(gpa);
}

/// Fetches the pictures of an old session one after the other. Takes ownership of `srcs`.
pub fn oldPicturesWorker(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, session_path: []u8, srcs: [][]u8, queue: *Queue) void {
    defer {
        gpa.free(session_path);
        for (srcs) |s| gpa.free(s);
        gpa.free(srcs);
    }
    for (srcs) |src| {
        io.checkCancel() catch return;
        var picture = fetch(gpa, io, endpoint, session_path, src);
        send(gpa, io, queue, .{ .src = src }, picture) catch if (picture) |*p| p.deinit(gpa);
    }
}

/// The pictures that still wait, the latest first (caller frees).
pub fn wanted(gpa: Allocator, entries: []const chat_entry.ChatEntry) Allocator.Error![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| gpa.free(s);
        out.deinit(gpa);
    }
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        for (entries[i].images.items) |img| {
            if (img.state != .coming or out.items.len == max_old) continue;
            const src = try gpa.dupe(u8, img.src);
            errdefer gpa.free(src);
            try out.append(gpa, src);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn fetch(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, session_path: []const u8, src: []const u8) ?Picture {
    const file = fetchFile(gpa, io, endpoint, session_path, src) orelse return null;
    defer gpa.free(file);
    return Picture.fromFile(gpa, file) catch |err| {
        log.debug("a picture cannot be shown: {t}", .{err});
        return null;
    };
}

/// The file the session keeps under the name `src` (caller frees).
fn fetchFile(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, session_path: []const u8, src: []const u8) ?[]u8 {
    const path = (if (std.mem.cutPrefix(u8, src, "media:")) |file|
        gpa.print("{s}/media/{s}", .{ session_path, file })
    else if (std.mem.cutPrefix(u8, src, "artifact:")) |file|
        gpa.print("{s}/artifacts/{s}", .{ session_path, file })
    else
        return null) catch return null;
    defer gpa.free(path);
    var resp = http.requestJsonLimited(gpa, io, endpoint, "GET", path, null, max_file) catch return null;
    defer resp.deinit(gpa);
    if (resp.status != 200) return null;
    return gpa.dupe(u8, resp.body) catch null;
}

/// Where a picture goes.
const Place = struct { call_id: []const u8 = "", index: u32 = 0, src: []const u8 = "", last: bool = true };

/// Hands `picture` over to the interface; it still belongs to the caller when this fails.
fn send(gpa: Allocator, io: std.Io, queue: *Queue, to: Place, picture: ?Picture) !void {
    const own_id = try gpa.dupe(u8, to.call_id);
    errdefer gpa.free(own_id);
    const own_src = try gpa.dupe(u8, to.src);
    errdefer gpa.free(own_src);
    try queue.putOneUncancelable(io, .{ .custom = .{ .picture = .{ .call_id = own_id, .index = to.index, .src = own_src, .last = to.last, .picture = picture } } });
}

test "a large picture is shrunk for the terminal, and keeps a small copy for the others" {
    const gpa = std.testing.allocator;
    const px = try gpa.alloc(u8, 1000 * 500 * 3);
    defer gpa.free(px);
    @memset(px, 90);
    const file = try protocol.png.encodeRgb(gpa, .{ .width = 1000, .height = 500, .pixels = px });
    defer gpa.free(file);
    var p = try Picture.fromFile(gpa, file);
    defer p.deinit(gpa);
    try std.testing.expectEqual(768, p.w);
    try std.testing.expectEqual(384, p.h);
    try std.testing.expectEqual(96, p.mosaic.?.width);
    try std.testing.expectError(error.InvalidPng, Picture.fromFile(gpa, "not a picture"));
}

test "all of a picture comes as it is, its size when it is far, its colors when they are wanted" {
    const gpa = std.testing.allocator;
    const px = try gpa.alloc(u8, 1000 * 500 * 3);
    defer gpa.free(px);
    @memset(px, 90);
    const file = try protocol.png.encodeRgb(gpa, .{ .width = 1000, .height = 500, .pixels = px });
    defer gpa.free(file);
    var whole = try Full.of(gpa, .{ .ticket = 1 }, file);
    defer whole.deinit(gpa);
    try std.testing.expectEqualStrings(file, whole.png);
    var far = try Full.of(gpa, .{ .ticket = 1, .most = 400 }, file);
    defer far.deinit(gpa);
    try std.testing.expect(far.w == 400 and far.h == 200 and far.pixels == null);
    var cells = try Full.of(gpa, .{ .ticket = 1, .pixels = true }, file);
    defer cells.deinit(gpa);
    try std.testing.expect(cells.w == 1000 and cells.pixels.?.width == 1000 and cells.png.len == 0);
}

test "progress is said in words for all four drawing parts and old events" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Diffusion, step 4 of 12", (Progress{ .step = 4, .steps = 12 }).words(&buf));
    try std.testing.expectEqualStrings("picture 2 of 4, waits for room on the card", (Progress{ .stage = .waiting, .image = 1, .images = 4 }).words(&buf));
    try std.testing.expectEqualStrings("VAE encode 1/2 tiles", Progress.fromEvent(.{
        .type = .image_stage,
        .stage = "encode",
        .part = "vae",
        .done = 1,
        .total = 2,
        .unit = "tiles",
    }).words(&buf));
    try std.testing.expectEqualStrings("Text encoder 12/36 layers", Progress.fromEvent(.{
        .type = .image_stage,
        .stage = "encode",
        .part = "text",
        .done = 12,
        .total = 36,
        .unit = "layers",
    }).words(&buf));
    try std.testing.expectEqualStrings("Text encoder, cached", Progress.fromEvent(.{
        .type = .image_stage,
        .stage = "encode",
        .part = "text",
        .done = 36,
        .total = 36,
        .unit = "layers",
        .cached = .{ .flag = true },
    }).words(&buf));
    try std.testing.expectEqualStrings("Diffusion, loading 2048/7300 MiB", Progress.fromEvent(.{
        .type = .image_stage,
        .stage = "denoise",
        .part = "weights",
        .done = 2048,
        .total = 7300,
        .unit = "MiB",
    }).words(&buf));
    try std.testing.expectEqualStrings("picture 1 of 4, VAE decode 3/12 tiles", Progress.fromEvent(.{
        .type = .image_stage,
        .stage = "decode",
        .part = "vae",
        .image = 0,
        .images = 4,
        .done = 3,
        .total = 12,
        .unit = "tiles",
    }).words(&buf));
    // Old neutrino without part/done/total/unit/cached invents nothing.
    try std.testing.expectEqualStrings("Text encoder", Progress.fromEvent(.{ .type = .image_stage, .stage = "encode" }).words(&buf));
    try std.testing.expectEqualStrings("Diffusion", Progress.fromEvent(.{ .type = .image_stage, .stage = "denoise" }).words(&buf));
    try std.testing.expectEqualStrings("VAE decode", Progress.fromEvent(.{ .type = .image_stage, .stage = "decode" }).words(&buf));
}
