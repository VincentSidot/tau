//! Shared Neutrino `#156` ↔ `tau` `#30` generation termination diagnostics
//! (`StopReason` and repetition `LoopMetrics`).

const std = @import("std");

/// Granular termination reason returned by Neutrino (`choices[0].stop_reason`)
/// with graceful fallback from standard OpenAI `finish_reason`.
pub const StopReason = enum {
    eos,
    stop_sequence,
    tool_calls,
    max_tokens,
    repetition_loop,
    unreadable_tool_calls,
    cancelled,

    /// Parses a Neutrino `stop_reason` string (returns `null` for unknown/empty).
    pub fn parseStopReason(raw: []const u8) ?StopReason {
        if (std.mem.eql(u8, raw, "eos")) return .eos;
        if (std.mem.eql(u8, raw, "stop_sequence")) return .stop_sequence;
        if (std.mem.eql(u8, raw, "tool_calls")) return .tool_calls;
        if (std.mem.eql(u8, raw, "max_tokens")) return .max_tokens;
        if (std.mem.eql(u8, raw, "repetition_loop")) return .repetition_loop;
        if (std.mem.eql(u8, raw, "unreadable_tool_calls")) return .unreadable_tool_calls;
        if (std.mem.eql(u8, raw, "cancelled")) return .cancelled;
        return null;
    }

    /// Fallback parser from standard OpenAI `choices[0].finish_reason`.
    pub fn parseFinishReason(raw: []const u8) ?StopReason {
        if (std.mem.eql(u8, raw, "stop")) return .eos;
        if (std.mem.eql(u8, raw, "tool_calls")) return .tool_calls;
        if (std.mem.eql(u8, raw, "length")) return .max_tokens;
        return null;
    }

    /// Canonical wire label matching Neutrino `#156`.
    pub fn label(self: StopReason) []const u8 {
        return @tagName(self);
    }
};

/// Hybrid n-gram + logit-entropy loop detector metrics emitted by Neutrino `#156`
/// when `stop_reason == "repetition_loop"`.
pub const LoopMetrics = struct {
    window_tokens: u32 = 0,
    unique_ngram_ratio: f32 = 0.0,
    period_tokens: u32 = 0,
    mean_entropy: f32 = 0.0,
};

test "StopReason parses Neutrino stop_reason and OpenAI finish_reason fallback" {
    try std.testing.expectEqual(StopReason.eos, StopReason.parseStopReason("eos").?);
    try std.testing.expectEqual(StopReason.stop_sequence, StopReason.parseStopReason("stop_sequence").?);
    try std.testing.expectEqual(StopReason.tool_calls, StopReason.parseStopReason("tool_calls").?);
    try std.testing.expectEqual(StopReason.max_tokens, StopReason.parseStopReason("max_tokens").?);
    try std.testing.expectEqual(StopReason.repetition_loop, StopReason.parseStopReason("repetition_loop").?);
    try std.testing.expectEqual(StopReason.cancelled, StopReason.parseStopReason("cancelled").?);
    try std.testing.expect(StopReason.parseStopReason("unknown") == null);

    try std.testing.expectEqual(StopReason.eos, StopReason.parseFinishReason("stop").?);
    try std.testing.expectEqual(StopReason.tool_calls, StopReason.parseFinishReason("tool_calls").?);
    try std.testing.expectEqual(StopReason.max_tokens, StopReason.parseFinishReason("length").?);
}
