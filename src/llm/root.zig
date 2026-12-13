//! HTTP/SSE client for `neutrino-serve` (with OpenAI fallback) and deterministic
//! `MockLlm` for unit testing `core/` (`M1`).

const std = @import("std");

/// Capabilities discovered from the upstream inference server (`GET /health`).
pub const Capabilities = struct {
    neutrino_native: bool = false,
    sessions: bool = false,
    vision: bool = false,
    elastic_vram: bool = false,
};

test "default capabilities start conservative" {
    const caps: Capabilities = .{};
    try std.testing.expect(!caps.neutrino_native);
}
