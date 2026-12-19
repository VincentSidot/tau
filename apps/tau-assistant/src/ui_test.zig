//! Unit tests for `apps/tau-assistant/src/ui.zig` (Kitty key decoding,
//! multi-agent header metrics, and atomic VRAM/RAM stacked bars).

const std = @import("std");
const ui = @import("ui.zig");

test "decodeInput maps Kitty press/repeat/release and legacy ASCII into voice KeyEvents" {
    const p = ui.decodeInput("\x1b[32u");
    try std.testing.expect(p.is_kitty);
    try std.testing.expectEqual(ui.KeyEvent.space_press, p.event.?);

    const rep = ui.decodeInput("\x1b[32;1:2u");
    try std.testing.expect(rep.is_kitty);
    try std.testing.expect(rep.event == null);

    const rel = ui.decodeInput("\x1b[32;1:3u");
    try std.testing.expect(rel.is_kitty);
    try std.testing.expectEqual(ui.KeyEvent.space_release, rel.event.?);

    const cc = ui.decodeInput("\x1b[99;5u");
    try std.testing.expect(cc.is_kitty);
    try std.testing.expectEqual(ui.KeyEvent.quit, cc.event.?);

    const leg = ui.decodeInput(" ");
    try std.testing.expect(!leg.is_kitty);
    try std.testing.expectEqual(ui.KeyEvent.space_legacy, leg.event.?);

    const r = ui.decodeInput("r");
    try std.testing.expectEqual(ui.KeyEvent.cycle_thinking, r.event.?);
}

test "VoiceRenderer renders live multi-agent count and aggregated prefill/decode tok/s" {
    const gpa = std.testing.allocator;
    var renderer = ui.VoiceRenderer.init(gpa);
    defer renderer.deinit();

    _ = try renderer.renderFrameToSlice(120, 24, .{
        .session_id = "s-demo-1",
        .state = .thinking,
        .ptt_hold_mode = false,
        .voice_name = "amy",
        .lang = "fr",
        .speed = 1.0,
        .thinking = "off",
        .show_thoughts = false,
        .screen_vision = false,
        .hands_free = true,
        .mic_muted = false,
        .eou_holding = false,
        .jev_status = "",
        .vu_milli = 0,
        .rec_ms = 0,
        .active_tasks = 1,
        .telemetry = .{
            .connected = true,
            .active_slots = 2,
            .max_slots = 4,
            .queued_requests = 0,
            .running_tasks = 1,
            .decode_tps = 268.4,
            .prefill_tps = 4320.0,
            .vram_used_mib = 21_606,
        },
        .notice = "",
        .scroll_offset = 0,
        .items = &.{},
    });
    const row0 = try renderer.screen.frontRowTextAlloc(gpa, 0);
    defer gpa.free(row0);
    try std.testing.expect(std.mem.find(u8, row0, "2/4") != null);
    try std.testing.expect(std.mem.find(u8, row0, "pre 4.3k t/s") != null);
    try std.testing.expect(std.mem.find(u8, row0, "dec 268.4 t/s") != null);
    try std.testing.expect(std.mem.find(u8, row0, "21.1G") != null);
}

test "VoiceRenderer renders atomic VRAM and Host RAM stacked bars with live aux legend and [g] toggle" {
    const gpa = std.testing.allocator;
    var renderer = ui.VoiceRenderer.init(gpa);
    defer renderer.deinit();

    var snap: ui.ViewSnapshot = .{
        .session_id = "s-mem-1",
        .state = .speaking,
        .ptt_hold_mode = false,
        .voice_name = "amy",
        .lang = "fr",
        .speed = 1.0,
        .thinking = "off",
        .show_thoughts = false,
        .show_mem_bars = true,
        .screen_vision = false,
        .hands_free = true,
        .mic_muted = false,
        .eou_holding = false,
        .jev_status = "",
        .vu_milli = 0,
        .rec_ms = 0,
        .active_tasks = 0,
        .telemetry = .{
            .connected = true,
            .active_slots = 1,
            .max_slots = 4,
            .vram_used_mib = 21_504,
            .vram_total_mib = 24_576,
            .vram_ceiling_mib = 23_200,
            .moe_vram_mib = 14_336,
            .moe_host_mib = 17_000,
            .moe_resident_pct = 86.0,
            .kv_vram_mib = 2_048,
            .kv_host_mib = 3_072,
            .stt_vram_mib = 280,
            .tts_vram_mib = 708,
            .jev_vram_mib = 260,
            .aux_vram_mib = 1_248,
            .aux_pinned_mib = 1_120,
            .ram_used_mib = 32_768,
            .ram_total_mib = 65_536,
        },
        .notice = "",
        .scroll_offset = 0,
        .items = &.{},
    };

    _ = try renderer.renderFrameToSlice(140, 24, snap);
    const vram_row = try renderer.screen.frontRowTextAlloc(gpa, 1);
    defer gpa.free(vram_row);
    const ram_row = try renderer.screen.frontRowTextAlloc(gpa, 2);
    defer gpa.free(ram_row);

    try std.testing.expect(std.mem.find(u8, vram_row, "VRAM") != null);
    try std.testing.expect(std.mem.find(u8, vram_row, "core") != null);
    try std.testing.expect(std.mem.find(u8, vram_row, "moe") != null);
    try std.testing.expect(std.mem.find(u8, vram_row, "(86%)") != null);
    try std.testing.expect(std.mem.find(u8, vram_row, "stt 280M") != null);
    try std.testing.expect(std.mem.find(u8, vram_row, "tts 708M") != null);
    try std.testing.expect(std.mem.find(u8, vram_row, "jev 260M") != null);
    try std.testing.expect(std.mem.find(u8, vram_row, "│") != null);
    try std.testing.expect(std.mem.find(u8, ram_row, "RAM") != null);

    snap.show_mem_bars = false;
    _ = try renderer.renderFrameToSlice(140, 24, snap);
    const hdr_no_bars = try renderer.screen.frontRowTextAlloc(gpa, 0);
    defer gpa.free(hdr_no_bars);
    try std.testing.expect(std.mem.find(u8, hdr_no_bars, "21.0G") != null);
}
