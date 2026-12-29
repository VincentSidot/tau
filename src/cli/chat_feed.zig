//! What happens in the daemon while `tau chat` is open, as `GET /events` tells it: a conversation
//! by voice that begins in any window, MCP servers that changed, sessions that got a name, and what
//! it announces.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_notice = @import("chat_notice.zig");
const chat_stream = @import("chat_stream.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Event = chat_stream.ChatAsyncEvent;
const Queue = std.Io.Queue(tui.app.AppEvent(Event));

/// The daemon keeps its last events and tells them again: none has this number, so it begins with
/// what comes next.
const from_now = std.math.maxInt(u32);
const retry_ms = 2000;

/// A session has this name now: tau gave it, or someone did, here or elsewhere.
pub const Renamed = struct {
    id: []u8,
    title: []u8,

    fn init(gpa: Allocator, id: []const u8, title: []const u8) Allocator.Error!Renamed {
        const own = try gpa.dupe(u8, id);
        errdefer gpa.free(own);
        return .{ .id = own, .title = try gpa.dupe(u8, title) };
    }

    /// Releases both texts.
    pub fn deinit(self: *Renamed, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.title);
    }
};

/// The thread that listens.
pub const Feed = struct {
    left: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,
    tried: bool = false,

    /// Begins to listen, once.
    pub fn start(self: *Feed, gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, queue: *Queue) void {
        if (self.tried) return;
        self.tried = true;
        self.future = io.concurrent(listen, .{ gpa, io, endpoint, &self.left, queue }) catch |err| {
            log.debug("the daemon is not listened to: {t}", .{err});
            return;
        };
    }

    /// Stops listening.
    pub fn stop(self: *Feed, io: std.Io) void {
        self.left.store(true, .release);
        if (self.future) |*f| f.cancel(io);
        self.future = null;
    }
};

const Ear = struct {
    gpa: Allocator,
    io: std.Io,
    queue: *Queue,

    fn onLine(raw: *anyopaque, line: []const u8) void {
        const self: *Ear = @ptrCast(@alignCast(raw));
        const ev = read(self.gpa, line) orelse return;
        self.queue.putOne(self.io, .{ .custom = ev }) catch return;
    }
};

/// What a line changes here, if it does.
fn read(gpa: Allocator, line: []const u8) ?Event {
    const Said = struct { type: []const u8, session_id: ?[]const u8 = null, title: ?[]const u8 = null, notification: ?protocol.notify.NotifyPayload = null };
    const parsed = std.json.parseFromSlice(Said, gpa, line, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (std.mem.eql(u8, parsed.value.type, "voice_started")) return .conversation;
    if (std.mem.eql(u8, parsed.value.type, "mcp_changed")) return .servers_changed;
    if (std.mem.eql(u8, parsed.value.type, "notify")) {
        return .{ .notices = chat_notice.Told.one(gpa, parsed.value.notification orelse return null) catch return null };
    }
    if (std.mem.eql(u8, parsed.value.type, "session_updated")) {
        // Without a title nothing is known of it: it has none, or the vault is locked.
        const id = parsed.value.session_id orelse return null;
        const title = parsed.value.title orelse return .sessions_changed;
        return .{ .renamed = Renamed.init(gpa, id, title) catch return null };
    }
    if (std.mem.eql(u8, parsed.value.type, "session_deleted")) {
        return .{ .session_gone = Renamed.init(gpa, parsed.value.session_id orelse return null, "") catch return null };
    }
    return null;
}

fn listen(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, left: *const std.atomic.Value(bool), queue: *Queue) void {
    var ear: Ear = .{ .gpa = gpa, .io = io, .queue = queue };
    var buf: [48]u8 = undefined;
    const path = std.mem.print(&buf, "/events?after={d}", .{from_now}) catch return;
    while (!left.load(.acquire)) {
        http.getSseCancelable(gpa, io, endpoint, path, left, .{ .ctx = &ear, .onJsonLineFn = Ear.onLine }) catch |err|
            log.debug("the daemon stopped telling: {t}", .{err});
        // One leaves: the pause before another try would only hold the window.
        if (left.load(.acquire)) return;
        io.sleep(.fromMilliseconds(retry_ms), .awake) catch return;
        // Something may have changed while nobody listened.
        queue.putOne(io, .{ .custom = .told_again }) catch return;
    }
}

test "only what changes something here is kept of what the daemon tells" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(Event.conversation, read(gpa, "{\"seq\":4,\"type\":\"voice_started\",\"session_id\":\"s-1\"}").?);
    try std.testing.expectEqual(Event.servers_changed, read(gpa, "{\"seq\":5,\"type\":\"mcp_changed\",\"status\":\"reload\"}").?);
    try std.testing.expect(read(gpa, "{\"seq\":6,\"type\":\"voice_ended\",\"session_id\":\"s-1\"}") == null);
    try std.testing.expect(read(gpa, "{") == null);
    var named = read(gpa, "{\"seq\":7,\"type\":\"session_updated\",\"session_id\":\"s-1\",\"title\":\"Tides\"}").?;
    defer named.deinit(gpa);
    try std.testing.expectEqualStrings("Tides", named.renamed.title);
    try std.testing.expectEqual(Event.sessions_changed, read(gpa, "{\"seq\":8,\"type\":\"session_updated\",\"session_id\":\"s-1\"}").?);
    var gone = read(gpa, "{\"seq\":9,\"type\":\"session_deleted\",\"session_id\":\"s-1\"}").?;
    defer gone.deinit(gpa);
    try std.testing.expectEqualStrings("s-1", gone.session_gone.id);
    var said = read(gpa, "{\"seq\":10,\"type\":\"notify\",\"session_id\":\"s-1\",\"notification\":{\"id\":\"n-1\",\"kind\":\"answer_ready\",\"session_id\":\"s-1\",\"severity\":\"info\",\"title\":\"tau has finished\",\"ts_ms\":5,\"seen\":false}}").?;
    defer said.notices.deinit();
    try std.testing.expectEqualStrings("n-1", said.notices.items[0].id);
}

test "no sound while someone talks with tau in another window" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const chat_tui = @import("chat_tui.zig");
    var state = try @import("chat_tui_test.zig").makeMockState(gpa, io, "s-mock-feed");
    defer state.deinit();
    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 80, 24, false);
    defer harness.deinit();
    try std.testing.expect(model.hears());
    _ = try harness.send(.{ .custom = .conversation });
    try std.testing.expect(!model.hears());
    _ = try harness.send(.{ .custom = .{ .telemetry = .{ .voices = 1 } } });
    try std.testing.expect(!model.hears());
    _ = try harness.send(.{ .custom = .{ .telemetry = .{} } });
    try std.testing.expect(model.hears());
}
