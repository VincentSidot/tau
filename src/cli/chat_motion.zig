//! How much the interface moves: `TAU_MOTION=off|small|all`.

const std = @import("std");

/// Amount of movement on the screen.
pub const Motion = enum {
    /// Nothing moves by itself.
    off,
    /// The line only.
    small,
    /// The line and the short films.
    all,

    /// Reads the value of `TAU_MOTION`; anything else means `all`.
    pub fn parse(raw: ?[]const u8) Motion {
        const v = raw orelse return .all;
        if (std.mem.eql(u8, v, "off") or std.mem.eql(u8, v, "0")) return .off;
        return if (std.mem.eql(u8, v, "small")) .small else .all;
    }
};

test "movement can be turned down or off" {
    try std.testing.expectEqual(Motion.off, Motion.parse("off"));
    try std.testing.expectEqual(Motion.small, Motion.parse("small"));
    try std.testing.expectEqual(Motion.all, Motion.parse(null));
}
