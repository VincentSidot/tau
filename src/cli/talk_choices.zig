//! How one talks with tau, kept from one start of `tau chat` to the next: the voice, what one
//! speaks, the pace, and who says when one is done.

const std = @import("std");
const talk = @import("talk.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const log = std.log.scoped(.talk);

/// Slowest pace, in percent.
pub const min_pace = 50;
/// Fastest pace, in percent.
pub const max_pace = 150;

/// What is asked for on the command line; the rest is as it was the last time.
pub const Asked = struct {
    voice: ?[]const u8 = null,
    lang: ?[]const u8 = null,
    effect: ?[]const u8 = null,
    pace: ?u8 = null,
    hands_free: ?bool = null,
    /// One question, one answer, and it leaves.
    once: bool = false,

    /// Reads the option `rest[i]`: any of these starts a conversation. Returns `false` for another one.
    pub fn parse(asked: *?Asked, rest: []const []const u8, i: *usize) error{ MissingValue, InvalidNumber }!bool {
        const f = rest[i.*];
        var out = asked.* orelse Asked{};
        const takes = for ([_][]const u8{ "--voice", "--lang", "--effect", "--speed" }) |name| {
            if (std.mem.eql(u8, f, name)) break true;
        } else false;
        if (takes) {
            i.* += 1;
            if (i.* >= rest.len) return error.MissingValue;
            const value = rest[i.*];
            switch (f[2]) {
                'v' => out.voice = value,
                'l' => out.lang = value,
                'e' => out.effect = value,
                else => {
                    const n = std.fmt.parseFloat(f32, value) catch return error.InvalidNumber;
                    const percent = @round(n * 100);
                    if (!(percent >= min_pace and percent <= max_pace)) return error.InvalidNumber;
                    out.pace = @intFromFloat(percent);
                },
            }
        } else if (std.mem.eql(u8, f, "--hands-free")) {
            out.hands_free = true;
        } else if (std.mem.eql(u8, f, "--hold")) {
            out.hands_free = false;
        } else if (std.mem.eql(u8, f, "--once")) {
            out.once = true;
        } else if (!std.mem.eql(u8, f, "--talk")) return false;
        asked.* = out;
        return true;
    }
};

/// The choices. An empty voice or language is the one of the daemon.
pub const Choices = struct {
    voice: talk.Short = .of(""),
    lang: talk.Short = .of(""),
    effect: talk.Short = .of(""),
    pace: u8 = 100,
    hands_free: bool = true,

    const File = struct { voice: []const u8 = "", lang: []const u8 = "", effect: []const u8 = "", pace: u8 = 100, hands_free: bool = true };

    /// Those of the last time, or the usual ones when there is no such file.
    pub fn read(gpa: Allocator, io: Io, path: []const u8) Choices {
        const text = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4096)) catch |err| {
            if (err != error.FileNotFound) log.warn("choices not read: {t}", .{err});
            return .{};
        };
        defer gpa.free(text);
        const got = std.json.parseFromSlice(File, gpa, text, .{ .ignore_unknown_fields = true }) catch |err| {
            log.warn("choices not read: {t}", .{err});
            return .{};
        };
        defer got.deinit();
        const f = got.value;
        return .{ .voice = .of(f.voice), .lang = .of(f.lang), .effect = .of(f.effect), .pace = std.math.clamp(f.pace, min_pace, max_pace), .hands_free = f.hands_free };
    }

    /// Changes what was asked for.
    pub fn with(self: Choices, asked: Asked) Choices {
        var out = self;
        if (asked.voice) |v| out.voice = .of(v);
        if (asked.lang) |l| out.lang = .of(l);
        if (asked.effect) |e| out.effect = .of(e);
        if (asked.pace) |p| out.pace = p;
        if (asked.hands_free) |h| out.hands_free = h;
        return out;
    }

    /// Keeps them for the next time.
    pub fn write(self: *const Choices, gpa: Allocator, io: Io, path: []const u8) void {
        self.put(gpa, io, path) catch |err| log.warn("choices not kept: {t}", .{err});
    }

    fn put(self: *const Choices, gpa: Allocator, io: Io, path: []const u8) !void {
        const text = try std.json.Stringify.valueAlloc(gpa, File{ .voice = self.voice.slice(), .lang = self.lang.slice(), .effect = self.effect.slice(), .pace = self.pace, .hands_free = self.hands_free }, .{});
        defer gpa.free(text);
        const dir = Io.Dir.cwd();
        if (std.Io.Dir.path.dirname(path)) |d| try dir.createDirPath(io, d);
        try dir.writeFile(io, .{ .sub_path = path, .data = text });
    }
};

/// Where they are: `$XDG_STATE_HOME/tau/talk.json`, or under `~/.local/state`.
pub fn pathAlloc(gpa: Allocator, map: *const std.process.Environ.Map) Allocator.Error!?[]u8 {
    if (map.get("XDG_STATE_HOME")) |d| if (d.len > 0) return try gpa.print("{s}/tau/talk.json", .{d});
    if (map.get("HOME")) |d| if (d.len > 0) return try gpa.print("{s}/.local/state/tau/talk.json", .{d});
    return null;
}

test "the choices come back, and what is asked for wins" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const path = try gpa.print("{s}/new/talk.json", .{root});
    defer gpa.free(path);
    try std.testing.expectEqual(100, Choices.read(gpa, io, path).pace);
    const kept: Choices = .{ .voice = .of("jm"), .pace = 115, .hands_free = false };
    kept.write(gpa, io, path);
    const back = Choices.read(gpa, io, path).with(.{ .lang = "en", .pace = 80 });
    try std.testing.expectEqualStrings("jm", back.voice.slice());
    try std.testing.expectEqualStrings("en", back.lang.slice());
    try std.testing.expect(back.pace == 80 and !back.hands_free);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"pace\":" });
    try std.testing.expect(Choices.read(gpa, io, path).hands_free);
}
