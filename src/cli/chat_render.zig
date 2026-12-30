//! Plain words for a turn that ended early.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

/// Why the answer stops there (`null` for a normal end): what happened, then what to do.
pub fn formatStopWarningAlloc(
    gpa: Allocator,
    stop_reason: ?protocol.StopReason,
    loop_metrics: ?protocol.LoopMetrics,
    max_steps_reached: bool,
    steps: u32,
) Allocator.Error!?[]u8 {
    if (stop_reason) |sr| switch (sr) {
        .repetition_loop => {
            if (loop_metrics) |lm| {
                const pct: u32 = @intFromFloat(@round(@max(@as(f32, 0.0), @min(@as(f32, 1.0), lm.unique_ngram_ratio)) * 100.0));
                return try gpa.print(
                    "It was repeating itself, so it was stopped\nThe same {d} tokens again and again, {d}% of the text new.",
                    .{ lm.period_tokens, pct },
                );
            }
            return try gpa.dupe(u8, "It was repeating itself, so it was stopped");
        },
        .max_tokens => return try gpa.dupe(u8, "The answer was too long and stops here\nAsk it to go on."),
        .unreadable_tool_calls => return try gpa.dupe(u8, "Stopped: the model kept emitting unreadable tool calls"),
        else => {},
    };
    if (max_steps_reached) {
        return try gpa.print("It paused after {d} steps\nSay anything and it goes on.", .{steps});
    }
    return null;
}

test "formatStopWarningAlloc formats repetition_loop, max_tokens, and max_steps warnings" {
    const gpa = std.testing.allocator;
    const w_loop = (try formatStopWarningAlloc(gpa, .repetition_loop, .{
        .window_tokens = 256,
        .unique_ngram_ratio = 0.14,
        .period_tokens = 38,
        .mean_entropy = 0.012,
    }, false, 1)).?;
    defer gpa.free(w_loop);
    try std.testing.expectEqualStrings("It was repeating itself, so it was stopped\nThe same 38 tokens again and again, 14% of the text new.", w_loop);

    const w_trunc = (try formatStopWarningAlloc(gpa, .max_tokens, null, false, 1)).?;
    defer gpa.free(w_trunc);
    try std.testing.expect(std.mem.find(u8, w_trunc, "too long") != null);

    const w_steps = (try formatStopWarningAlloc(gpa, .tool_calls, null, true, 16)).?;
    defer gpa.free(w_steps);
    try std.testing.expect(std.mem.find(u8, w_steps, "paused after 16 steps") != null);

    try std.testing.expect((try formatStopWarningAlloc(gpa, .eos, null, false, 1)) == null);
}
