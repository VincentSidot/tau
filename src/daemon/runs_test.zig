//! Unit tests for `RunRegistry` and `SessionRun` ring compaction (`#47`, `#55`).

const std = @import("std");
const runs_mod = @import("runs.zig");
const client_tools = @import("client_tools.zig");

test "RunRegistry #47: delta merge on replay, resync on stale cursor, client_tool filter, vault lock scrub & bounded cap" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var reg = runs_mod.RunRegistry.init(gpa, io);
    reg.ring_cap = 16;
    defer reg.deinit();

    // 1. Start run, push 3 deltas + 1 tool_call_request + 1 turn_done.
    const run = try reg.beginRun("s-1", .turn, "hello", true, false);
    defer run.release();

    var pc: client_tools.PendingClientCalls = .{};
    defer pc.deinit(gpa);
    try pc.register(gpa, io, "s-1", "tc-done");
    try pc.register(gpa, io, "s-1", "tc-live");
    _ = pc.submit(gpa, io, "s-1", .{ .call_id = "tc-done", .output = "ok", .exit_code = 0 });

    run.pushEvent(.{ .type = .delta, .text = "Hel" });
    run.pushEvent(.{ .type = .delta, .text = "lo " });
    run.pushEvent(.{ .type = .delta, .text = "world" });
    run.pushEvent(.{ .type = .tool_call_request, .call_id = "tc-done", .name = "desktop", .arguments = "{}" });
    run.pushEvent(.{ .type = .tool_call_request, .call_id = "tc-live", .name = "desktop", .arguments = "{}" });
    run.pushEvent(.{ .type = .turn_done, .head = "n2", .steps = 1 });
    reg.completeRun(run, .done);

    // Replay from 0: 3 deltas merge into ONE "Hello world" with id: 3; tc-done skipped; tc-live kept.
    var out1: std.Io.Writer.Allocating = .init(gpa);
    defer out1.deinit();
    run.streamToWriter(gpa, &out1.writer, null, null, null, 0, false, &pc);
    const s1 = out1.written();
    try std.testing.expect(std.mem.find(u8, s1, "id: 3\ndata: {\"type\":\"delta\",\"text\":\"Hello world\"}") != null);
    try std.testing.expect(std.mem.find(u8, s1, "tc-done") == null);
    try std.testing.expect(std.mem.find(u8, s1, "tc-live") != null);
    try std.testing.expect(std.mem.find(u8, s1, "id: 6\n") != null);

    // 2. Overflow ring (cap=16) and verify stale `after` emits `resync`.
    const run2 = try reg.beginRun("s-2", .turn, "big", true, false);
    defer run2.release();
    for (0..25) |_| {
        run2.pushEvent(.{ .type = .delta, .text = "x" });
    }
    reg.completeRun(run2, .done);
    var out2: std.Io.Writer.Allocating = .init(gpa);
    defer out2.deinit();
    run2.streamToWriter(gpa, &out2.writer, null, null, null, 2, false, null);
    try std.testing.expect(std.mem.find(u8, out2.written(), "\"type\":\"resync\"") != null);

    // 3. Vault lock scrubs buffered rings.
    reg.dropAllOnVaultLock();
    try std.testing.expect(reg.latestForSession("s-1") == null);

    // 4. Bounded finished runs: 105 finished runs prune cleanly down to <= max_finished_runs.
    for (0..105) |k| {
        var sb: [32]u8 = undefined;
        const sid = try std.mem.print(&sb, "s-cap-{d}", .{k});
        const rk = try reg.beginRun(sid, .turn, "p", true, false);
        reg.completeRun(rk, .done);
        rk.release();
    }
    reg.pruneFinished();
    try std.testing.expect(reg.runs.items.len <= runs_mod.max_finished_runs);

    // 5. client_tools timeout_ms=0 with 0 subscribers fails after grace period instead of hanging forever.
    var subs = std.atomic.Value(u32).init(0);
    var cancel_f = std.atomic.Value(bool).init(false);
    try pc.register(gpa, io, "s-grace", "tc-orphan");
    var gout = try pc.awaitResultWithGrace(gpa, io, "s-grace", "tc-orphan", 0, &cancel_f, null, &subs, 50);
    defer gout.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 124), gout.exit_code);
    try std.testing.expect(std.mem.find(u8, gout.output, "no attached subscriber") != null);
}

test "SessionRun image_step compaction retains only latest preview per image across 4x12 steps and two subscribers (#55)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var reg = runs_mod.RunRegistry.init(gpa, io);
    defer reg.deinit();
    reg.ring_cap = 16;

    const run = try reg.beginRun("s-img", .turn, "draw 4", true, false);
    defer run.release();

    // Push 4 images x 12 denoising steps = 48 events into a ring of capacity 16.
    for (0..4) |img_i| {
        for (1..13) |st| {
            var pbuf: [64]u8 = undefined;
            const prev_b64 = try std.mem.print(&pbuf, "IMG{d}_STEP{d}", .{ img_i, st });
            run.pushEvent(.{
                .type = .image_step,
                .call_id = "call-img-1",
                .image = @intCast(img_i),
                .images = 4,
                .step = .{ .num = @intCast(st) },
                .steps = 12,
                .preview = .{ .mime = "image/png", .w = 128, .h = 96, .b64 = prev_b64 },
            });
        }
    }
    reg.completeRun(run, .done);

    // Ring must hold ONLY 4 entries (latest step 12 for each of the 4 images), never overflowing cap 16!
    try std.testing.expectEqual(@as(usize, 4), run.ring_len);

    // Two independent subscribers replaying from 0 both see only step 12 for images 0..3.
    for (0..2) |_| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        run.streamToWriter(gpa, &out.writer, null, null, null, 0, false, null);
        const s = out.written();
        try std.testing.expect(std.mem.find(u8, s, "IMG0_STEP12") != null);
        try std.testing.expect(std.mem.find(u8, s, "IMG1_STEP12") != null);
        try std.testing.expect(std.mem.find(u8, s, "IMG2_STEP12") != null);
        try std.testing.expect(std.mem.find(u8, s, "IMG3_STEP12") != null);
        try std.testing.expect(std.mem.find(u8, s, "IMG0_STEP1\"") == null);
    }
}

test "SessionRun copies last_phase inline so freed transient progress stage never UAFs on tool phase" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var reg = runs_mod.RunRegistry.init(gpa, io);
    defer reg.deinit();

    const run = try reg.beginRun("s-uaf", .turn, "test", true, false);
    defer run.release();

    const PhaseLog = struct {
        count: usize = 0,
        last_buf: [32]u8 = @splat(0),
        last_len: usize = 0,

        fn onPhase(raw: *anyopaque, _: []const u8, _: []const u8, ph: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
            const n = @min(ph.len, self.last_buf.len);
            @memcpy(self.last_buf[0..n], ph[0..n]);
            self.last_len = n;
        }
    };
    var plog: PhaseLog = .{};
    run.on_event_ctx = &plog;
    run.onPhaseFn = PhaseLog.onPhase;

    // Push a 4-byte transient stage ("room") from heap memory that is immediately poisoned and freed.
    {
        const tmp_stage = try gpa.dupe(u8, "room");
        run.pushEvent(.{ .type = .progress, .stage = tmp_stage, .phase = "prefilling" });
        @memset(tmp_stage, 0xAA);
        gpa.free(tmp_stage);
    }
    try std.testing.expectEqual(@as(usize, 1), plog.count);
    try std.testing.expectEqualStrings("room", plog.last_buf[0..plog.last_len]);

    // Same 4-byte stage ("room") from a new buffer must deduplicate cleanly without reading freed memory.
    {
        const tmp_stage2 = try gpa.dupe(u8, "room");
        defer gpa.free(tmp_stage2);
        run.pushEvent(.{ .type = .progress, .stage = tmp_stage2, .phase = "prefilling" });
    }
    try std.testing.expectEqual(@as(usize, 1), plog.count);

    // Following 4-byte phase ("tool") must compare against the copied buffer and emit cleanly.
    run.pushEvent(.{ .type = .tool_start, .call_id = "c1", .name = "read", .arguments = "{}" });
    try std.testing.expectEqual(@as(usize, 2), plog.count);
    try std.testing.expectEqualStrings("tool", plog.last_buf[0..plog.last_len]);
    reg.completeRun(run, .done);
}
