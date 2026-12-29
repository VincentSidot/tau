//! What happens in the daemon while `tau chat` is open, as `GET /events` tells it: a conversation
//! by voice that begins in any window, and MCP servers that changed.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_stream = @import("chat_stream.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Event = chat_stream.ChatAsyncEvent;
const Queue = std.Io.Queue(tui.app.AppEvent(Event));

/// The daemon keeps its last events and tells them again: none has this number, so it begins with
/// what comes next.
const from_now = std.math.maxInt(u32);
const retry_ms = 2000;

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
    const parsed = std.json.parseFromSlice(struct { type: []const u8 }, gpa, line, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (std.mem.eql(u8, parsed.value.type, "voice_started")) return .conversation;
    if (std.mem.eql(u8, parsed.value.type, "mcp_changed")) return .servers_changed;
    return null;
}

fn listen(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, left: *const std.atomic.Value(bool), queue: *Queue) void {
    var ear: Ear = .{ .gpa = gpa, .io = io, .queue = queue };
    var buf: [48]u8 = undefined;
    const path = std.mem.print(&buf, "/events?after={d}", .{from_now}) catch return;
    while (!left.load(.acquire)) {
        http.getSseCancelable(gpa, io, endpoint, path, left, .{ .ctx = &ear, .onJsonLineFn = Ear.onLine }) catch |err|
            log.debug("the daemon stopped telling: {t}", .{err});
        io.sleep(.fromMilliseconds(retry_ms), .awake) catch return;
        // Something may have changed while nobody listened.
        queue.putOne(io, .{ .custom = .servers_changed }) catch return;
    }
}

test "only what changes something here is kept of what the daemon tells" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(Event.conversation, read(gpa, "{\"seq\":4,\"type\":\"voice_started\",\"session_id\":\"s-1\"}").?);
    try std.testing.expectEqual(Event.servers_changed, read(gpa, "{\"seq\":5,\"type\":\"mcp_changed\",\"status\":\"reload\"}").?);
    try std.testing.expect(read(gpa, "{\"seq\":6,\"type\":\"voice_ended\",\"session_id\":\"s-1\"}") == null);
    try std.testing.expect(read(gpa, "{") == null);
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
