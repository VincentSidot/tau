//! Per-session turn & inference progress wire types (`#100`, `neutrino#188`).
//!
//! Pure data structures and stage-to-legacy-phase mapping with zero I/O or business logic.

const std = @import("std");

/// Legacy inference phase kept populated for existing UIs (`tau chat`, TUI inspector).
pub const LivePhase = enum {
    idle,
    prefilling,
    decoding,

    /// Parses a wire phase string, defaulting unknown strings to `.idle`.
    pub fn parse(raw: []const u8) LivePhase {
        if (std.mem.eql(u8, raw, "prefilling")) return .prefilling;
        if (std.mem.eql(u8, raw, "decoding")) return .decoding;
        return .idle;
    }

    /// Wire string representation.
    pub fn label(self: LivePhase) []const u8 {
        return switch (self) {
            .idle => "idle",
            .prefilling => "prefilling",
            .decoding => "decoding",
        };
    }

    /// Maps a `#100` / `neutrino#188` canonical stage string to the closest legacy `LivePhase`.
    pub fn fromStage(stage: []const u8) LivePhase {
        if (std.mem.eql(u8, stage, "decode")) return .decoding;
        if (stage.len == 0 or std.mem.eql(u8, stage, "idle")) return .idle;
        return .prefilling;
    }
};

/// Returns a static-lifetime canonical stage name matching `raw` (safe to pass across threads),
/// or `""` if unknown.
pub fn staticStageName(raw: []const u8) []const u8 {
    const known = [_][]const u8{
        "queued", "room",    "load",    "restore", "vision", "prefill", "decode", "save",
        "tools",  "compact", "context",
    };
    for (known) |k| {
        if (std.mem.eql(u8, raw, k)) return k;
    }
    return "";
}

/// Live per-session progress snapshot emitted on SSE `.progress` and voice WebSocket (`#100`).
/// Carries both the canonical `#100` / `neutrino#188` stage fields and legacy `phase` /
/// `prefill_done` / `prefill_total` fields for backward compatibility.
pub const LiveProgress = struct {
    /// Canonical stage: `"queued"|"room"|"load"|"restore"|"vision"|"prefill"|"decode"|"save"|"tools"|"compact"|"context"`.
    stage: []const u8 = "",
    done: u64 = 0,
    total: u64 = 0,
    unit: []const u8 = "",
    cached: u64 = 0,
    tps: f64 = 0.0,
    stage_ms: u64 = 0,
    elapsed_ms: u64 = 0,
    detail: ?[]const u8 = null,
    /// 1-based turn step index (`1` for initial prompt, `2` after first tool batch, ...).
    step: ?u32 = null,
    /// Optional sub-agent task ID when emitted by a background task.
    task_id: ?[]const u8 = null,

    // Legacy fields kept populated for existing TUI/CLI interfaces:
    phase: LivePhase = .idle,
    prefill_done: u64 = 0,
    prefill_total: u64 = 0,
    cached_tokens: u64 = 0,
    decode_tokens: u64 = 0,
    live_tps: f64 = 0.0,

    /// Returns a normalized copy ensuring legacy `phase`/`prefill_*`/`cached_tokens`/`live_tps`
    /// and canonical `stage`/`done`/`total`/`cached`/`tps` stay mutually consistent.
    pub fn normalized(self: LiveProgress) LiveProgress {
        var out = self;
        if (!std.math.isFinite(out.tps) or out.tps < 0.0) out.tps = 0.0;
        if (!std.math.isFinite(out.live_tps) or out.live_tps < 0.0) out.live_tps = 0.0;

        if (out.stage.len > 0) {
            out.phase = LivePhase.fromStage(out.stage);
            if (std.mem.eql(u8, out.stage, "prefill")) {
                if (out.prefill_done == 0 and out.done > 0) out.prefill_done = out.done;
                if (out.prefill_total == 0 and out.total > 0) out.prefill_total = out.total;
            } else if (std.mem.eql(u8, out.stage, "decode")) {
                if (out.decode_tokens == 0 and out.done > 0) out.decode_tokens = out.done;
            }
            if (out.cached_tokens == 0 and out.cached > 0) out.cached_tokens = out.cached;
            if (out.live_tps == 0.0 and out.tps > 0.0) out.live_tps = out.tps;
            if (out.tps == 0.0 and out.live_tps > 0.0) out.tps = out.live_tps;
        } else {
            out.stage = switch (out.phase) {
                .prefilling => "prefill",
                .decoding => "decode",
                .idle => "",
            };
            if (out.phase == .prefilling) {
                if (out.done == 0) out.done = out.prefill_done;
                if (out.total == 0) out.total = out.prefill_total;
                if (out.unit.len == 0) out.unit = "tokens";
            } else if (out.phase == .decoding) {
                if (out.done == 0) out.done = out.decode_tokens;
                if (out.unit.len == 0) out.unit = "tokens";
            }
            if (out.cached == 0) out.cached = out.cached_tokens;
            if (out.tps == 0.0) out.tps = out.live_tps;
        }
        return out;
    }
};
