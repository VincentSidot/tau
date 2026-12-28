//! Dedicated unit tests for ticket `#70` in `tau-imagine`:
//! `prepareTurnBodyWithImage` leaves user `content` byte-for-byte untouched and
//! merges limits + image directives into `note` (combining with any client `note`).

const std = @import("std");
const dc = @import("daemon_client.zig");
const dstore = @import("director_store.zig");
const iprefs = @import("image_prefs.zig");
const studio = @import("studio.zig");

test "#70.7: tau-imagine leaves user content byte-for-byte intact and appends limits/image orders to note" {
    const gpa = std.testing.allocator;
    const caps: dc.CapabilitiesInfo = .{};

    const user_text = "Draw a lighthouse [Studio: keep my literal words]";
    const req_in =
        \\{"content":"Draw a lighthouse [Studio: keep my literal words]","note":"[Studio: region=[10,20,300,400]]"}
    ;
    const lim: dstore.PlanLimits = .{ .drafts = 4, .check = true, .rounds = null };
    const img: iprefs.ImagePrefs = .{ .aspect = "16:9", .megapixels = 2.0 };

    const fwd = try studio.prepareTurnBodyWithImage(gpa, req_in, lim, img, &caps);
    defer gpa.free(fwd);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, fwd, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;

    // `content` MUST be byte-for-byte identical to what the user typed!
    try std.testing.expectEqualStrings(user_text, obj.get("content").?.string);

    // `note` MUST contain the client's original note PLUS limits & image directives!
    const note = obj.get("note").?.string;
    try std.testing.expect(std.mem.find(u8, note, "[Studio: region=[10,20,300,400]]") != null);
    try std.testing.expect(std.mem.find(u8, note, "rounds=unlimited") != null);
    try std.testing.expect(std.mem.find(u8, note, "aspect=16:9") != null);
    try std.testing.expect(std.mem.find(u8, note, "megapixels=2.00") != null);
}
