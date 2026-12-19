//! Unit tests for `VoiceApp` async-task deferral and spoken `heard_bytes` interruption.

const std = @import("std");
const voice = @import("root.zig");
const tui = voice.tui;
const VoiceApp = voice.VoiceApp;

test "VoiceApp recording deferral buffers task_done and bundles onto user utterance (#76)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sid = try gpa.dupe(u8, "s-test-rec");
    var app = VoiceApp.init(gpa, io, .{
        .endpoint = .{ .unix = "/tmp/nonexistent-tau-test.sock" },
        .no_play = true,
    }, sid);
    defer app.deinit();

    // Simulate user actively holding [SPACE] (`state == .recording`).
    app.state = .recording;
    app.active_tasks = 1;
    app.handleTaskDone("t-7", "done", "Le build passe enfin.");

    // Recording must NOT be interrupted; task note is buffered for bundling.
    try std.testing.expectEqual(tui.VoiceState.recording, app.state);
    try std.testing.expectEqual(@as(u32, 0), app.active_tasks);
    try std.testing.expect(app.pending_task_notes.items.len > 0);
    try std.testing.expect(app.turn_thread == null);

    // When user finishes speaking, pending task notes bundle ahead of the utterance and clear.
    const bundled = app.drainAndBundlePendingTasks("Quoi de neuf sur le build ?").?;
    defer gpa.free(bundled);
    try std.testing.expect(std.mem.find(u8, bundled, "[async task t-7 (done) completed") != null);
    try std.testing.expect(std.mem.find(u8, bundled, "Le build passe enfin.") != null);
    try std.testing.expect(std.mem.find(u8, bundled, "[user utterance]\nQuoi de neuf sur le build ?") != null);
    try std.testing.expectEqual(@as(usize, 0), app.pending_task_notes.items.len);
}

test "VoiceApp speaking self-interrupt records exact heard_bytes cut on active assistant item (#76)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sid = try gpa.dupe(u8, "s-test-cut");
    var app = VoiceApp.init(gpa, io, .{
        .endpoint = .{ .unix = "/tmp/nonexistent-tau-test.sock" },
        .no_play = true,
    }, sid);
    defer app.deinit();

    var it: tui.TranscriptItem = .{ .role = .assistant };
    const full = "Bonjour, je vérifie la configuration de ton serveur maintenant.";
    try it.text.appendSlice(gpa, full);
    try app.items.append(gpa, it);
    app.active_assistant_idx = 0;
    app.state = .speaking;

    // Record two spoken spans (0..25 bytes = 0..1000ms, 25..full.len = 1000..2500ms).
    try app.heard_mapper.record(gpa, .{ .src_start = 0, .src_end = 25, .audio_start_ms = 0, .audio_end_ms = 1000 });
    try app.heard_mapper.record(gpa, .{ .src_start = 25, .src_end = full.len, .audio_start_ms = 1000, .audio_end_ms = 2500 });

    // Verify HeardMapper lands on a valid UTF-8 boundary strictly before end when cut at 1000ms.
    const hb = app.heard_mapper.heardBytesAt(full, 1000);
    try std.testing.expect(hb > 0 and hb < full.len);
    try std.testing.expect((full[hb] & 0xC0) != 0x80);

    // Calling interruptActive increments epoch, sets turn_cancel, and marks cut_bytes cleanly.
    const ep_before = app.epoch.load(.acquire);
    app.interruptActive();
    try std.testing.expectEqual(ep_before + 1, app.epoch.load(.acquire));
    try std.testing.expect(app.turn_cancel.load(.acquire));
    try std.testing.expect(app.items.items[0].cut_bytes != null);
    try std.testing.expect(app.items.items[0].cut_bytes.? < full.len);
}
