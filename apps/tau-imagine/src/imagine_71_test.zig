//! Dedicated unit tests for ticket `#71`: non-blocking `ToolWorker` + `TurnRelay`
//! live streaming (< 100 ms per `image_step` during a 1 s drawing, before `tool_end`),
//! < 200 ms mid-drawing cancellation without submitting a stale `tool_result`,
//! FIFO ordering with `turn_done` strictly last, and browser-disconnect persistence (`#54`).

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const executor = @import("executor.zig");
const studio = @import("studio.zig");

const Allocator = std.mem.Allocator;

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn sleepMs(io: std.Io, ms: u64) void {
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch |err| {
        std.log.scoped(.imagine).debug("test sleep interrupted: {t}", .{err});
    };
}

/// Simulated slow image backend that takes ~1 s (10 ticks x 100 ms) unless cancelled early,
/// emitting a real 4x4 PNG on completion.
const SlowImageBackend = struct {
    gpa: Allocator,
    io: std.Io,
    png_b64: []const u8,
    ticks: u32 = 10,
    tick_ms: u64 = 100,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    started_flag: std.atomic.Value(bool) = .init(false),
    completed_draws: std.atomic.Value(u32) = .init(0),
    mu: std.Io.Mutex = .init,
    artifacts: std.StringHashMapUnmanaged([]u8) = .empty,

    fn deinit(self: *SlowImageBackend) void {
        var it = self.artifacts.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            self.gpa.free(e.value_ptr.*);
        }
        self.artifacts.deinit(self.gpa);
    }

    fn cancelNow(raw: *anyopaque) void {
        const self: *SlowImageBackend = @ptrCast(@alignCast(raw));
        self.cancel_flag.store(true, .release);
    }

    fn backend(self: *SlowImageBackend) dc.Backend {
        return .{
            .ctx = self,
            .postImageFn = postImageImpl,
            .postVisionScoreFn = postVisionScoreImpl,
            .completeFn = completeImpl,
            .putArtifactFn = putArtifactImpl,
            .getArtifactFn = getArtifactImpl,
            .listArtifactsFn = listArtifactsImpl,
        };
    }

    fn postImageImpl(raw: *anyopaque, gpa: Allocator, _: bool, _: []const u8) dc.BackendError![]u8 {
        const self: *SlowImageBackend = @ptrCast(@alignCast(raw));
        self.started_flag.store(true, .release);
        var i: u32 = 0;
        while (i < self.ticks) : (i += 1) {
            if (self.cancel_flag.load(.acquire)) return error.DaemonError;
            sleepMs(self.io, self.tick_ms);
        }
        if (self.cancel_flag.load(.acquire)) return error.DaemonError;
        _ = self.completed_draws.fetchAdd(1, .acq_rel);
        return gpa.print("{{\"data\":[{{\"b64_json\":\"{s}\",\"seed\":77}}],\"model\":\"qwen-image-2.1-turbo\",\"width\":768,\"height\":768}}", .{self.png_b64});
    }

    fn postVisionScoreImpl(_: *anyopaque, gpa: Allocator, _: []const u8) dc.BackendError![]u8 {
        return gpa.dupe(u8, "{\"scores\":[]}");
    }

    fn completeImpl(_: *anyopaque, gpa: Allocator, _: protocol.CompleteRequest) dc.BackendError![]u8 {
        return gpa.dupe(u8, "clean red mug on oak table");
    }

    fn putArtifactImpl(raw: *anyopaque, _: Allocator, sid: []const u8, rel: []const u8, bytes: []const u8) dc.BackendError!void {
        const self: *SlowImageBackend = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const key = try self.gpa.print("{s}/{s}", .{ sid, rel });
        const val = self.gpa.dupe(u8, bytes) catch {
            self.gpa.free(key);
            return error.OutOfMemory;
        };
        const gop = self.artifacts.getOrPut(self.gpa, key) catch {
            self.gpa.free(key);
            self.gpa.free(val);
            return error.OutOfMemory;
        };
        if (gop.found_existing) {
            self.gpa.free(key);
            self.gpa.free(gop.value_ptr.*);
        }
        gop.value_ptr.* = val;
    }

    fn getArtifactImpl(raw: *anyopaque, gpa: Allocator, sid: []const u8, rel: []const u8) dc.BackendError![]u8 {
        const self: *SlowImageBackend = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const key = try self.gpa.print("{s}/{s}", .{ sid, rel });
        defer self.gpa.free(key);
        const val = self.artifacts.get(key) orelse return error.NotFound;
        return gpa.dupe(u8, val);
    }

    fn listArtifactsImpl(_: *anyopaque, gpa: Allocator, _: []const u8) dc.BackendError![]u8 {
        return gpa.dupe(u8, "{\"iters\":[],\"refs\":[],\"crops\":[]}");
    }
};

const TimedCapture = struct {
    gpa: Allocator,
    io: std.Io,
    fail_writes: bool = false,
    mu: std.Io.Mutex = .init,
    events: std.ArrayList(Entry) = .empty,
    submitted_count: std.atomic.Value(u32) = .init(0),
    submitted_done: std.Io.Condition = .init,

    const Entry = struct {
        line: []u8,
        ts_ms: i64,
    };

    fn deinit(self: *TimedCapture) void {
        for (self.events.items) |e| self.gpa.free(e.line);
        self.events.deinit(self.gpa);
    }

    fn writeLine(raw: *anyopaque, line: []const u8) bool {
        const self: *TimedCapture = @ptrCast(@alignCast(raw));
        if (self.fail_writes) return false;
        const ts = nowMs(self.io);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const dup = self.gpa.dupe(u8, line) catch return false;
        self.events.append(self.gpa, .{ .line = dup, .ts_ms = ts }) catch {
            self.gpa.free(dup);
            return false;
        };
        return true;
    }

    fn submitResult(raw: *anyopaque, _: Allocator, _: []const u8, _: protocol.ToolResultRequest) bool {
        const self: *TimedCapture = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        _ = self.submitted_count.fetchAdd(1, .acq_rel);
        self.submitted_done.broadcast(self.io);
        self.mu.unlock(self.io);
        return true;
    }
};

fn makeTinyPngB64(gpa: Allocator) ![]u8 {
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 150);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);
    const out = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(png_bytes.len));
    _ = std.base64.standard.Encoder.encode(out, png_bytes);
    return out;
}

test "#71.1+#71.5: each image_step leaves TurnRelay in <100 ms during a 1 s drawing, before tool_end, with turn_done last" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeTinyPngB64(gpa);
    defer gpa.free(png_b64);

    var slow: SlowImageBackend = .{ .gpa = gpa, .io = io, .png_b64 = png_b64, .ticks = 10, .tick_ms = 100 };
    defer slow.deinit();

    var caps: dc.CapabilitiesInfo = .{ .image_enabled = true };
    var tool_ctx: v1.ToolContext = .{
        .io = io,
        .session_id = "s-71-stream",
        .taste_dir = "/tmp",
        .caps = &caps,
        .backend = slow.backend(),
    };
    defer tool_ctx.deinit(gpa);

    var cap: TimedCapture = .{ .gpa = gpa, .io = io };
    defer cap.deinit();

    var worker: executor.ToolWorker = .{
        .gpa = gpa,
        .io = io,
        .tool_ctx = &tool_ctx,
        .sid = "s-71-stream",
        .submit_ctx = &cap,
        .submitToolResultFn = TimedCapture.submitResult,
    };
    worker.start();
    defer worker.finishAndJoin();

    var relay: studio.TurnRelay = .{
        .gpa = gpa,
        .tool_ctx = &tool_ctx,
        .sid = "s-71-stream",
        .write_ctx = &cap,
        .writeSseFn = TimedCapture.writeLine,
        .submit_ctx = &cap,
        .submitToolResultFn = TimedCapture.submitResult,
        .worker = &worker,
    };

    // 1. Daemon sends tool_call_request -> relay MUST return immediately (not block 1 s!).
    const t_req = nowMs(io);
    studio.TurnRelay.onLine(&relay,
        \\{"type":"tool_call_request","call_id":"c1","name":"generate_image","arguments":"{\"prompt\":\"a red mug\",\"tier\":\"draft\"}"}
    );
    try std.testing.expect(nowMs(io) - t_req < 100);

    // 2. While generate_image runs for ~1 s on worker thread, daemon streams 5 image_steps + image_done (`#89.6`).
    var step_emit_ts: [5]i64 = undefined;
    var step_idx: usize = 0;
    while (step_idx < 5) : (step_idx += 1) {
        sleepMs(io, 100);
        step_emit_ts[step_idx] = nowMs(io);
        const line = try gpa.print("{{\"type\":\"image_step\",\"call_id\":\"c1\",\"image\":0,\"images\":2,\"step\":{d},\"steps\":5}}", .{step_idx + 1});
        defer gpa.free(line);
        studio.TurnRelay.onLine(&relay, line);
    }
    const done_emit_ts = nowMs(io);
    studio.TurnRelay.onLine(&relay, "{\"type\":\"image_done\",\"call_id\":\"c1\",\"image\":0,\"images\":2,\"media\":\"media:draft0.png\",\"w\":512,\"h\":512,\"seed\":7}");

    // All 5 image_steps + image_done MUST already have been forwarded (< 100 ms latency each!) BEFORE the 1 s draw finishes.
    try std.testing.expectEqual(@as(usize, 7), cap.events.items.len);
    for (0..5) |i| {
        const latency_ms = cap.events.items[i + 1].ts_ms - step_emit_ts[i];
        try std.testing.expect(latency_ms < 100);
    }
    try std.testing.expect(cap.events.items[6].ts_ms - done_emit_ts < 100);
    try std.testing.expect(std.mem.find(u8, cap.events.items[6].line, "\"type\":\"image_done\"") != null);
    try std.testing.expect(std.mem.find(u8, cap.events.items[6].line, "\"media\":\"media:draft0.png\"") != null);

    // 3. Daemon sends tool_end + turn_done -> turn_done waits for worker and stays strictly last!
    studio.TurnRelay.onLine(&relay, "{\"type\":\"tool_end\",\"call_id\":\"c1\",\"name\":\"generate_image\",\"exit_code\":0}");
    studio.TurnRelay.onLine(&relay, "{\"type\":\"turn_done\",\"steps\":1}");

    try std.testing.expectEqual(@as(u32, 1), cap.submitted_count.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), slow.completed_draws.load(.acquire));
    const last_line = cap.events.items[cap.events.items.len - 1].line;
    try std.testing.expect(std.mem.find(u8, last_line, "\"type\":\"turn_done\"") != null);
    // Verify every image_step appeared strictly before tool_end.
    const tool_end_idx = cap.events.items.len - 2;
    try std.testing.expect(std.mem.find(u8, cap.events.items[tool_end_idx].line, "\"type\":\"tool_end\"") != null);
}

test "#71.3: cancelling mid-drawing emits final event in <200 ms and never posts a stale tool_result" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeTinyPngB64(gpa);
    defer gpa.free(png_b64);

    // Drawing would take 2 seconds (40 x 50 ms) if not cancelled.
    var slow: SlowImageBackend = .{ .gpa = gpa, .io = io, .png_b64 = png_b64, .ticks = 40, .tick_ms = 50 };
    defer slow.deinit();

    var caps: dc.CapabilitiesInfo = .{ .image_enabled = true };
    var tool_ctx: v1.ToolContext = .{
        .io = io,
        .session_id = "s-71-can",
        .taste_dir = "/tmp",
        .caps = &caps,
        .backend = slow.backend(),
    };
    defer tool_ctx.deinit(gpa);

    var cap: TimedCapture = .{ .gpa = gpa, .io = io };
    defer cap.deinit();

    var worker: executor.ToolWorker = .{
        .gpa = gpa,
        .io = io,
        .tool_ctx = &tool_ctx,
        .sid = "s-71-can",
        .submit_ctx = &cap,
        .submitToolResultFn = TimedCapture.submitResult,
        .cancel_ctx = &slow,
        .cancelActiveFn = SlowImageBackend.cancelNow,
    };
    worker.start();
    defer worker.finishAndJoin();

    var relay: studio.TurnRelay = .{
        .gpa = gpa,
        .tool_ctx = &tool_ctx,
        .sid = "s-71-can",
        .write_ctx = &cap,
        .writeSseFn = TimedCapture.writeLine,
        .submit_ctx = &cap,
        .submitToolResultFn = TimedCapture.submitResult,
        .worker = &worker,
    };

    studio.TurnRelay.onLine(&relay,
        \\{"type":"tool_call_request","call_id":"c1","name":"generate_image","arguments":"{\"prompt\":\"a slow draw\",\"tier\":\"draft\"}"}
    );

    // Wait until the worker actually enters postImageImpl.
    var wait_n: u32 = 0;
    while (!slow.started_flag.load(.acquire) and wait_n < 100) : (wait_n += 1) {
        sleepMs(io, 5);
    }
    try std.testing.expect(slow.started_flag.load(.acquire));

    // User presses Stop: daemon emits cancelled error -> relay MUST emit last event in < 200 ms!
    const t_cancel = nowMs(io);
    studio.TurnRelay.onLine(&relay, "{\"type\":\"error\",\"message\":\"turn cancelled\",\"reason\":\"cancelled\"}");
    const elapsed = nowMs(io) - t_cancel;
    try std.testing.expect(elapsed < 200);
    try std.testing.expectEqualStrings("cancelled", relay.last_stop_reason.?);

    worker.finishAndJoin();
    // Stale tool_result MUST NOT be submitted for the cancelled call!
    try std.testing.expectEqual(@as(u32, 0), cap.submitted_count.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), slow.completed_draws.load(.acquire));
}

test "#71.4: browser disconnect mid-turn still finishes worker tool and posts tool_result (#54)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeTinyPngB64(gpa);
    defer gpa.free(png_b64);

    var slow: SlowImageBackend = .{ .gpa = gpa, .io = io, .png_b64 = png_b64, .ticks = 2, .tick_ms = 20 };
    defer slow.deinit();

    var caps: dc.CapabilitiesInfo = .{ .image_enabled = true };
    var tool_ctx: v1.ToolContext = .{
        .io = io,
        .session_id = "s-71-gone",
        .taste_dir = "/tmp",
        .caps = &caps,
        .backend = slow.backend(),
    };
    defer tool_ctx.deinit(gpa);

    var cap: TimedCapture = .{ .gpa = gpa, .io = io, .fail_writes = true };
    defer cap.deinit();

    var worker: executor.ToolWorker = .{
        .gpa = gpa,
        .io = io,
        .tool_ctx = &tool_ctx,
        .sid = "s-71-gone",
        .submit_ctx = &cap,
        .submitToolResultFn = TimedCapture.submitResult,
    };
    worker.start();
    defer worker.finishAndJoin();

    var relay: studio.TurnRelay = .{
        .gpa = gpa,
        .tool_ctx = &tool_ctx,
        .sid = "s-71-gone",
        .write_ctx = &cap,
        .writeSseFn = TimedCapture.writeLine,
        .submit_ctx = &cap,
        .submitToolResultFn = TimedCapture.submitResult,
        .worker = &worker,
    };

    studio.TurnRelay.onLine(&relay, "{\"type\":\"delta\",\"text\":\"starting\"}");
    try std.testing.expect(relay.browser_gone);

    studio.TurnRelay.onLine(&relay,
        \\{"type":"tool_call_request","call_id":"c1","name":"generate_image","arguments":"{\"prompt\":\"still draws\",\"tier\":\"draft\"}"}
    );
    worker.waitForIdle();
    try std.testing.expectEqual(@as(u32, 1), slow.completed_draws.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), cap.submitted_count.load(.acquire));
}
