//! Zero-cost FR+EN adaptive `thinking=auto` router (`tau#11`) paired with
//! `neutrino#110` mid-generation `thinking_budget_tokens` and `first_step_entropy`
//! uncertainty escalation.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");

/// Recommended default sampling temperature: `1.0` for thinking turns (prevents
/// Qwen3/Qwen4 greedy `<think>` repetition loops) and `0.7` for non-thinking turns.
pub fn defaultTemperatureForEffort(reasoning_effort: ?[]const u8) f32 {
    if (reasoning_effort) |re| {
        if (std.mem.eql(u8, re, "off") or std.mem.eql(u8, re, "none")) return 0.7;
    }
    return 1.0;
}

/// System recovery nudge injected once when a turn truncates at `max_tokens` mid-`<tool_call>`.
pub const truncation_recovery_prompt: []const u8 =
    "Your previous output hit max_tokens before closing a tool call. Re-emit the tool call in smaller chunks or summarize your progress clearly.";

/// Returns `true` when truncated plain text contains an unclosed `<tool_call>` or `<function=` tag.
pub fn hasUnclosedToolCall(content: []const u8) bool {
    if (std.mem.findLast(u8, content, "<tool_call>")) |open_idx| {
        const close_idx = std.mem.findLast(u8, content, "</tool_call>");
        if (close_idx == null or close_idx.? < open_idx) return true;
    }
    if (std.mem.findLast(u8, content, "<function=")) |open_idx| {
        const close_idx = std.mem.findLast(u8, content, "</function>");
        if (close_idx == null or close_idx.? < open_idx) return true;
    }
    return false;
}

/// Tracks generation termination diagnostics (`#30`) across multi-step agent turns.
pub const TurnStopTracker = struct {
    stop_reason: ?protocol.StopReason = null,
    thinking_budget_hit: bool = false,
    loop_metrics: ?protocol.LoopMetrics = null,
    truncation_retries: u8 = 0,
    max_steps_reached: bool = false,
    broke_cleanly: bool = false,

    /// Updates state from one step's `CompletionResult`.
    pub fn record(self: *TurnStopTracker, comp: *const llm.CompletionResult) void {
        self.stop_reason = comp.stop_reason;
        if (comp.thinking_budget_hit) self.thinking_budget_hit = true;
        if (comp.loop_metrics != null) self.loop_metrics = comp.loop_metrics;
    }

    /// Returns `true` at most once when `max_tokens` cut an unclosed tool call and room remains.
    pub fn shouldRecoverTruncatedToolCall(self: *TurnStopTracker, content: []const u8, steps: u32, max_steps: ?u32) bool {
        if (self.stop_reason != .max_tokens) return false;
        if (self.truncation_retries >= 1) return false;
        if (max_steps) |limit| {
            if (steps + 1 >= limit) return false;
        }
        if (!hasUnclosedToolCall(content)) return false;
        self.truncation_retries += 1;
        return true;
    }
};

/// Resolved reasoning effort + optional soft thinking token cap for one turn.
pub const ThinkingDecision = struct {
    effort: []const u8,
    budget_tokens: ?u32 = null,
    include_entropy: bool = false,
};

/// Shannon entropy threshold (nats) on step 0 above which `thinking=auto` escalates
/// subsequent steps in the same turn to `"high"` with uncapped thinking budget.
pub const entropy_escalate_threshold: f32 = 1.5;

/// Classifies a user turn into `off` (short ack/greeting), `low` (soft-capped 256 tok),
/// or `high` (uncapped deep reasoning) in `< 0.05 ms` / `0 MiB VRAM`.
pub fn routeAuto(user_text: []const u8) ThinkingDecision {
    const trimmed = std.mem.trim(u8, user_text, " \t\r\n.,!?");
    if (trimmed.len == 0) return .{ .effort = "off", .budget_tokens = 0 };

    // Fast-path greetings / short acknowledgements (FR + EN).
    if (trimmed.len <= 24 and isShortAck(trimmed)) {
        return .{ .effort = "off", .budget_tokens = 0 };
    }

    // High-complexity cues: coding, debugging, refactoring, architecture, multi-step, delegation.
    if (trimmed.len >= 220 or hasHighCue(trimmed)) {
        return .{ .effort = "high", .budget_tokens = null, .include_entropy = false };
    }

    // Default safe tier: `"low"` with 256-token soft cap + step-0 entropy check for escalation.
    return .{ .effort = "low", .budget_tokens = 256, .include_entropy = true };
}

/// Resolves an explicit `reasoning_effort` flag (or `"auto"` -> `routeAuto`).
pub fn resolveForTurn(requested: ?[]const u8, user_text: []const u8) ThinkingDecision {
    const r = requested orelse return .{ .effort = "", .budget_tokens = null };
    if (std.mem.eql(u8, r, "auto")) return routeAuto(user_text);
    return .{ .effort = r, .budget_tokens = null };
}

fn isShortAck(s: []const u8) bool {
    const acks = [_][]const u8{
        "ok",      "okay",    "oki",    "oui",      "non",     "merci",
        "thanks",  "thank",   "you",    "top",      "nickel",  "parfait",
        "super",   "cool",    "yes",    "no",       "yep",     "nope",
        "salut",   "bonjour", "hello",  "hi",       "yo",      "yop",
        "coucou",  "go",      "vas-y",  "d'accord", "daccord", "entendu",
        "compris", "bon",     "marche",
        "ça",
        "ca",      "c'est",   "bonne",  "nuit",     "bye",     "nice",
        "bien",    "clair",
    };
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n.,!?;:");
    while (it.next()) |word| {
        count += 1;
        if (count > 4) return false;
        var matched = false;
        for (acks) |a| {
            if (std.ascii.eqlIgnoreCase(word, a)) {
                matched = true;
                break;
            }
        }
        if (!matched) return false;
    }
    return count > 0;
}

fn hasHighCue(s: []const u8) bool {
    const cues = [_][]const u8{
        "refactor",     "architect", "debug",      "bug",      "crash",
        "segfault",     "deadlock",  "race",       "kernel",   "benchmark",
        "optimis",      "optimiz",   "implement",
        "implément",
        "review",       "audit",     "compare",    "analyse",  "analyze",
        "plan",         "ticket",    "patch",      "diff",     "merge",
        "migrate",      "delegate",  "subagent",   "pipeline", "design",
        "pourquoi",     "why does",  "how should",
        "explique en détail",
        "step by step",
    };
    for (cues) |cue| {
        if (containsIgnoreCase(s, cue)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "routeAuto classifies FR+EN acks, lookups, and complex engineering prompts" {
    const d_ack = routeAuto("Oki nickel !");
    try std.testing.expectEqualStrings("off", d_ack.effort);
    try std.testing.expectEqual(@as(?u32, 0), d_ack.budget_tokens);

    const d_low = routeAuto("Quelle heure est-il ?");
    try std.testing.expectEqualStrings("low", d_low.effort);
    try std.testing.expectEqual(@as(?u32, 256), d_low.budget_tokens);
    try std.testing.expect(d_low.include_entropy);

    const d_high = routeAuto("Debug the deadlock in src/serve/vram_arbiter.zig");
    try std.testing.expectEqualStrings("high", d_high.effort);
    try std.testing.expectEqual(@as(?u32, null), d_high.budget_tokens);
}

test "hasUnclosedToolCall detects truncated XML tool calls and ignores closed ones" {
    try std.testing.expect(hasUnclosedToolCall("Applying patch...\n<tool_call><function=edit><parameter=path>a.zig"));
    try std.testing.expect(!hasUnclosedToolCall("<tool_call><function=edit></function></tool_call>"));
    try std.testing.expect(!hasUnclosedToolCall("Normal truncated prose without tags."));
}
