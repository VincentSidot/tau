//! Pure agent loop (`Store` + `Llm` + `Tools` -> `Events`) (`M1`).
//! Knows neither HTTP/sockets nor terminal I/O so it is 100 % unit-testable.

const std = @import("std");
const store = @import("store");
const tools = @import("tools");

/// Minimal M0 engine summary aggregating store and tool registry state.
pub const Engine = struct {
    sessions: store.Store = .{},

    /// Returns active session count.
    pub fn sessionCount(self: *const Engine) u32 {
        return self.sessions.count();
    }

    /// Returns total registered tool count.
    pub fn toolCount(_: *const Engine) u32 {
        return @intCast(tools.core_tools.len);
    }
};

test "engine reports initial core tools and zero sessions" {
    const eng: Engine = .{};
    try std.testing.expectEqual(@as(u32, 0), eng.sessionCount());
    try std.testing.expectEqual(@as(u32, 4), eng.toolCount());
}
