//! Append-only JSONL session tree store (`M1`).
//! Pure filesystem I/O with zero network or LLM dependencies.

const std = @import("std");

/// Placeholder session store state (expanded in M1 with JSONL append-only trees).
pub const Store = struct {
    session_count: u32 = 0,

    /// Returns the number of tracked sessions.
    pub fn count(self: *const Store) u32 {
        return self.session_count;
    }
};

test "empty store reports zero sessions" {
    const s: Store = .{};
    try std.testing.expectEqual(@as(u32, 0), s.count());
}
