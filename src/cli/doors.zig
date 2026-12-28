//! Where the two neighbors of tau listen: tau-imagine, which draws, and kerr, which knows.
//! The same addresses and variables as tau studio.

const std = @import("std");
const protocol = @import("protocol");

const Map = std.process.Environ.Map;

/// Their addresses.
pub const Doors = struct {
    imagine: protocol.Endpoint = default_imagine,
    /// Empty when nobody could tell where it is.
    kerr: protocol.Endpoint = .{ .unix = "" },

    const default_imagine: protocol.Endpoint = .{ .tcp = .{ .host = "127.0.0.1", .port = 7430 } };

    /// Reads `TAU_IMAGINE_URL` and `KERR_UNIX_SOCKET`. The result borrows from `map` and `room`.
    pub fn fromMap(map: *const Map, room: *[128]u8) Doors {
        var out: Doors = .{};
        if (map.get("TAU_IMAGINE_URL")) |url| {
            if (protocol.parseHostPort(url)) |at| out.imagine = .{ .tcp = at } else |_| out.imagine = .{ .unix = "" };
        }
        const said = map.get("KERR_UNIX_SOCKET") orelse "";
        const run = map.get("XDG_RUNTIME_DIR") orelse "";
        out.kerr = .{ .unix = if (said.len > 0) said else if (run.len > 0) std.mem.print(room, "{s}/kerr/kerr.sock", .{run}) catch "" else "" };
        return out;
    }
};

test "the doors are those of tau studio, or those one says" {
    const gpa = std.testing.allocator;
    var map: Map = .init(gpa);
    defer map.deinit();
    var room: [128]u8 = undefined;
    try std.testing.expectEqual(7430, Doors.fromMap(&map, &room).imagine.tcp.port);
    try map.put("TAU_IMAGINE_URL", "http://127.0.0.1:9/");
    try map.put("XDG_RUNTIME_DIR", "/run/user/7");
    const d: Doors = .fromMap(&map, &room);
    try std.testing.expectEqual(9, d.imagine.tcp.port);
    try std.testing.expectEqualStrings("/run/user/7/kerr/kerr.sock", d.kerr.unix);
    // An address one cannot read must not send words somewhere else.
    try map.put("TAU_IMAGINE_URL", "nowhere");
    try std.testing.expectEqualStrings("", Doors.fromMap(&map, &room).imagine.unix);
}
