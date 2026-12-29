//! Pictures in `tau chat`. tau-imagine draws, checks and retouches; here one says how, in a
//! sentence, and its session is a thread like the others: only the turns go through its door.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat = @import("chat.zig");
const chat_entry = @import("chat_entry.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const Queue = std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));

/// How long an answer about what can draw is believed.
const fresh_ms = 60_000;
/// Models kept, at most.
pub const max_painters = 12;

/// Limits tau-imagine sets.
pub const max_drafts = 8;
/// Same, for the times it retouches.
pub const max_rounds = 50;

/// Formats of a picture: the first one leaves it to tau.
pub const shapes = [_]struct { name: []const u8, hint: []const u8 = "" }{
    .{ .name = "the format that fits", .hint = "tau chooses" },
    .{ .name = "1:1", .hint = "square" },
    .{ .name = "4:3", .hint = "old screen" },
    .{ .name = "3:2", .hint = "photograph" },
    .{ .name = "16:9", .hint = "wide" },
    .{ .name = "3:4", .hint = "upright" },
    .{ .name = "2:3", .hint = "poster" },
    .{ .name = "9:16", .hint = "phone" },
};

/// What can draw now, as tau-imagine says.
pub const Painters = struct {
    names: [max_painters][48]u8 = undefined,
    lens: [max_painters]u8 = @splat(0),
    count: u8 = 0,
    state: State = .unknown,

    /// Whether a picture can be asked for.
    pub const State = enum { unknown, ready, no_model, away };

    /// The `i`-th model.
    pub fn name(self: *const Painters, i: usize) []const u8 {
        return self.names[i][0..self.lens[i]];
    }

    fn read(gpa: Allocator, body: []const u8) Painters {
        const Said = struct {
            image: struct { enabled: bool = false, models: []const struct { id: []const u8 } = &.{} } = .{},
        };
        const parsed = std.json.parseFromSlice(Said, gpa, body, .{ .ignore_unknown_fields = true }) catch return .{ .state = .away };
        defer parsed.deinit();
        var out: Painters = .{ .state = if (parsed.value.image.enabled) .ready else .no_model };
        for (parsed.value.image.models) |m| {
            if (out.count == max_painters or m.id.len > out.names[0].len) continue;
            @memcpy(out.names[out.count][0..m.id.len], m.id);
            out.lens[out.count] = @intCast(m.id.len);
            out.count += 1;
        }
        return out;
    }
};

/// The start screen of a picture, and what one chose on it.
pub const ImagineUi = struct {
    /// The start screen starts a picture, not a thread.
    on: bool = false,
    drafts: u8 = 4,
    /// In `shapes`.
    shape: u8 = 0,
    /// 0 is any, then the painters in their order.
    painter: u8 = 0,
    check: bool = true,
    /// `null`: as many as it wants.
    rounds: ?u8 = 3,
    painters: Painters = .{},
    asked_ms: ?i64 = null,
    /// The format the thread on the page was started with.
    given: []const u8 = "auto",

    /// Keeps what tau-imagine said. A painter that left is not kept.
    pub fn apply(self: *ImagineUi, got: Painters) void {
        if (self.painter > got.count) self.painter = 0;
        self.painters = got;
    }

    /// The format, as tau-imagine calls it.
    pub fn aspect(self: *const ImagineUi) []const u8 {
        return if (self.shape == 0) "auto" else shapes[self.shape].name;
    }

    /// The model that was chosen, or nothing.
    pub fn painterName(self: *const ImagineUi) ?[]const u8 {
        return if (self.painter == 0) null else self.painters.name(self.painter - 1);
    }

    /// Why nothing can be drawn, or nothing.
    pub fn trouble(self: *const ImagineUi) ?[]const u8 {
        return switch (self.painters.state) {
            .unknown, .ready => null,
            .no_model => "no model to draw with",
            .away => "tau-imagine is not running",
        };
    }

    /// The orders of a first turn, to go after the last field of its body.
    fn orders(self: *const ImagineUi, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        const rounds: ?u8 = if (self.check) self.rounds else 0;
        try out.print(gpa, ",\"limits\":{{\"drafts\":{d},\"check\":{},\"rounds\":{?d}}},\"image\":{{\"aspect\":\"{s}\",\"model\":", .{ self.drafts, self.check, rounds, self.aspect() });
        try protocol.appendJsonString(gpa, out, self.painterName() orelse "auto");
        try out.append(gpa, '}');
    }
};

/// Asks what can draw, when the start screen shows it and the last answer is old.
pub fn refresh(m: *Model, ctx: *Ctx) void {
    const ui = &m.imagine;
    if (!m.enable_network or !ui.on) return;
    const wait: i64 = if (ui.painters.state == .ready) fresh_ms else 3000;
    if (ui.asked_ms) |at| if (m.now_ms - at < wait) return;
    ui.asked_ms = m.now_ms;
    ctx.spawn(paintersWorker, .{ m.gpa, ctx.io, m.state.doors.imagine, ctx.queue }) catch |err| log.debug("tau-imagine not asked: {t}", .{err});
}

fn paintersWorker(gpa: Allocator, io: std.Io, door: protocol.Endpoint, queue: *Queue) void {
    var got: Painters = .{ .state = .away };
    if (http.requestJson(gpa, io, door, "GET", "/capabilities", null)) |resp| {
        var r = resp;
        defer r.deinit(gpa);
        if (r.status == 200) got = .read(gpa, r.body);
    } else |err| log.debug("tau-imagine does not answer: {t}", .{err});
    queue.putOneUncancelable(io, .{ .custom = .{ .painters = got } }) catch |err| log.debug("painters not told: {t}", .{err});
}

/// Opens a session of tau-imagine in the place of this empty one. Returns `false`, and says why,
/// when it cannot.
pub fn begin(m: *Model, io: std.Io) Allocator.Error!bool {
    const st = m.state;
    if (m.enable_network) {
        const body = try std.json.Stringify.valueAlloc(m.gpa, .{ .cwd = st.newFolder() }, .{});
        defer m.gpa.free(body);
        var resp = http.requestJson(m.gpa, io, st.doors.imagine, "POST", "/sessions", body) catch {
            m.setToast(.err, "tau-imagine is not running");
            return false;
        };
        defer resp.deinit(m.gpa);
        const Made = struct { id: []const u8, branch: []const u8 = "main" };
        const parsed = std.json.parseFromSlice(Made, m.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
            m.setToast(.err, "tau-imagine could not start a picture");
            return false;
        };
        defer parsed.deinit();
        m.leaveSession(io);
        try st.setSession(parsed.value.id, parsed.value.branch, st.newFolder());
        st.private = false;
        // So that it is known for what it is when it is opened again.
        const path = try m.gpa.print("/sessions/{s}", .{st.session_id});
        defer m.gpa.free(path);
        if (http.requestJson(m.gpa, io, st.endpoint, "PATCH", path, "{\"kind\":\"imagine\"}")) |r| {
            var done = r;
            done.deinit(m.gpa);
        } else |err| log.debug("the kind of the session was not kept: {t}", .{err});
    }
    st.draws = true;
    m.imagine.on = false;
    return true;
}

/// The body of a turn for tau-imagine (caller frees). The pictures sent along are given to it
/// first: the first one is what it works on, the others are models to follow.
pub fn turnBody(m: *Model, io: std.Io, content: []const u8, pngs: []const chat_stream.PastedImageCopy, first: bool) (Allocator.Error || error{NotSent})![]u8 {
    const gpa = m.gpa;
    var note: std.ArrayList(u8) = .empty;
    defer note.deinit(gpa);
    var uris: std.ArrayList([]const u8) = .empty;
    defer {
        for (uris.items) |u| gpa.free(u);
        uris.deinit(gpa);
    }
    for (pngs, 0..) |p, i| {
        const base = first and i == 0;
        const id = try upload(gpa, io, m.state, p.png_bytes, base);
        defer gpa.free(id);
        if (note.items.len > 0) try note.appendSlice(gpa, "; ");
        if (base) try note.appendSlice(gpa, "base.png uploaded as source 0") else try note.print(gpa, "reference {s} uploaded", .{id});
        const uri = try chat_stream.encodePngBytesToDataUri(gpa, p.png_bytes);
        errdefer gpa.free(uri);
        try uris.append(gpa, uri);
    }
    const plain = try std.json.Stringify.valueAlloc(gpa, protocol.TurnRequest{
        .content = content,
        .images = uris.items,
        .branch = m.state.branch,
        .reasoning_effort = m.state.reasoning,
        .note = if (note.items.len > 0) note.items else null,
        .detach = true,
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(plain);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, plain[0 .. plain.len - 1]);
    // It keeps the orders with the picture: they are said once.
    if (first) {
        try m.imagine.orders(gpa, &out);
        m.imagine.given = m.imagine.aspect();
    }
    try out.append(gpa, '}');
    return out.toOwnedSlice(gpa);
}

fn upload(gpa: Allocator, io: std.Io, st: *const chat.ChatState, png: []const u8, base: bool) (Allocator.Error || error{NotSent})![]u8 {
    const path = try gpa.print("/sessions/{s}/artifacts/upload?kind={s}", .{ st.session_id, if (base) "base" else "ref" });
    defer gpa.free(path);
    var resp = http.requestRaw(gpa, io, st.endpoint, "POST", path, "application/octet-stream", png, 1 << 16) catch return error.NotSent;
    defer resp.deinit(gpa);
    if (resp.status != 200 and resp.status != 201) return error.NotSent;
    const parsed = std.json.parseFromSlice(struct { id: []const u8 = "" }, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return error.NotSent;
    defer parsed.deinit();
    return gpa.dupe(u8, parsed.value.id);
}

/// Where the session has the picture `finish_imagine` kept, from what it answered. Its number
/// is better than `final.png`, which the next one takes.
pub fn keptPicture(said: []const u8, buf: *[64]u8) []const u8 {
    const line = said[0 .. std.mem.findScalar(u8, said, '\n') orelse said.len];
    const n = numberAfter(line, "(iteration ") orelse numberAfter(line, "saved source '") orelse return "artifact:final.png";
    return std.mem.print(buf, "artifact:iters/iter_{d:0>2}.png", .{n}) catch "artifact:final.png";
}

fn numberAfter(s: []const u8, mark: []const u8) ?u32 {
    const at = (std.mem.find(u8, s, mark) orelse return null) + mark.len;
    const end = std.mem.findNonePos(u8, s, at, "0123456789") orelse s.len;
    return std.fmt.parseInt(u32, s[at..end], 10) catch null;
}

/// Whether tau-imagine worked in these entries: nobody else has these tools.
pub fn isIn(entries: []const chat_entry.ChatEntry) bool {
    for (entries) |e| for (e.blocks.items) |b| {
        const call = b.call orelse continue;
        for ([_][]const u8{ "set_plan", "finish_imagine" }) |name| if (std.mem.eql(u8, call.name, name)) return true;
    };
    return false;
}

test "the picture that was kept is the one with its number" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("artifact:iters/iter_05.png", keptPicture("finished: saved source '5' -> final.png\nsummary: x", &buf));
    try std.testing.expectEqualStrings("artifact:iters/iter_12.png", keptPicture("finished: promoted draft '2' (8x8) -> final.png at chosen size 9x9 (iteration 12)\nx", &buf));
    try std.testing.expectEqualStrings("artifact:final.png", keptPicture("finished: saved source 'final' -> final.png", &buf));
}

test "the sentence of a picture says real orders" {
    const gpa = std.testing.allocator;
    var ui: ImagineUi = .{};
    ui.apply(.read(gpa, "{\"image\":{\"enabled\":true,\"models\":[{\"id\":\"fast-one\"},{\"id\":\"fine-one\"}]}}"));
    try std.testing.expectEqual(null, ui.trouble());
    ui.painter = 2;
    ui.shape = 1;
    ui.rounds = null;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try ui.orders(gpa, &out);
    try std.testing.expectEqualStrings(",\"limits\":{\"drafts\":4,\"check\":true,\"rounds\":null},\"image\":{\"aspect\":\"1:1\",\"model\":\"fine-one\"}", out.items);
    // The painter one chose may leave.
    ui.apply(.read(gpa, "{\"image\":{\"enabled\":false}}"));
    try std.testing.expectEqual(null, ui.painterName());
    try std.testing.expect(ui.trouble() != null);
    try std.testing.expectEqual(.away, Painters.read(gpa, "not json").state);
}
