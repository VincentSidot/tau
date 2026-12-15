//! QA robustness tests for `cli` (`#9`): CLI argument parser fuzzing.

const std = @import("std");
const args = @import("args.zig");

const testing = std.testing;

fn fuzzParseArgs(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var argv_buf: [32][]const u8 = undefined;
    var argc: usize = 0;
    var it = std.mem.splitAny(u8, input, "\x00\n ");
    while (it.next()) |tok| {
        if (tok.len == 0) continue;
        if (argc >= argv_buf.len) break;
        argv_buf[argc] = tok;
        argc += 1;
    }

    _ = args.parseArgs(argv_buf[0..argc]) catch return;
}

test "fuzz CLI parseArgs never panics on arbitrary argument vectors" {
    try testing.fuzz({}, fuzzParseArgs, .{
        .corpus = &.{
            "",
            "--help",
            "--version",
            "daemon --listen 127.0.0.1:9999 --log-level debug",
            "send -s sess-1 -b main --allowed-tools read,edit hello",
            "chat --no-daemon --neutrino http://127.0.0.1:8081 --thoughts",
            "voice --speed not_a_float --voice gaspard --once",
            "vram --free 4096 --ceiling 22000 --no-auto",
            "heard -s s1 --bytes -1",
        },
    });
}
