//! Per-language stop and backchannel cue word lists for smart barge-in (`#81`).
//!
//! Single source of truth shared by `tau daemon` (`GET /sessions/:id/voice`)
//! and `apps/tau-assistant/`. Zero heap allocations.

const std = @import("std");

/// Lexical verdict for a short ended utterance heard while tau is speaking.
pub const WordVerdict = enum {
    /// Utterance contains an explicit stop / interrupt cue (always cuts).
    stop,
    /// Every word in the utterance is a brief acknowledgement / backchannel (never cuts).
    backchannel,
    /// Neither list matched (or transcript empty): defer to Jev `barge_in` probability.
    neutral,
};

/// Per-language stop and backchannel vocabularies (ASCII-normalized, lowercase).
pub const LanguageCues = struct {
    lang: []const u8,
    stop_words: []const []const u8,
    stop_bigrams: []const [2][]const u8,
    backchannel_words: []const []const u8,
    backchannel_bigrams: []const [2][]const u8,
};

/// Canonical cue lists indexed by ISO-639-1 language prefix (`#81`).
pub const language_cues = [_]LanguageCues{
    .{
        .lang = "fr",
        .stop_words = &.{
            "stop",
            "arrete",
            "arretez",
            "attends",
            "attendez",
            "non",
            "tais-toi",
            "taisez-vous",
            "silence",
            "chut",
            "coupe",
        },
        .stop_bigrams = &.{
            .{ "tais", "toi" },
            .{ "taisez", "vous" },
        },
        .backchannel_words = &.{
            "oui",
            "ouais",
            "ouep",
            "ok",
            "okay",
            "d'accord",
            "daccord",
            "hum",
            "hm",
            "hmm",
            "hmmm",
            "mm",
            "mmm",
            "mhm",
            "mh",
            "aha",
            "ah",
            "eh",
            "uh-huh",
            "voila",
            "compris",
            "entendu",
            "merci",
            "parfait",
            "super",
            "cool",
        },
        .backchannel_bigrams = &.{
            .{ "d", "accord" },
            .{ "uh", "huh" },
            .{ "c'est", "bon" },
            .{ "tres", "bien" },
        },
    },
    .{
        .lang = "en",
        .stop_words = &.{
            "stop",
            "wait",
            "no",
            "nope",
            "quiet",
            "silence",
            "pause",
            "hold",
        },
        .stop_bigrams = &.{
            .{ "hold", "on" },
            .{ "shut", "up" },
        },
        .backchannel_words = &.{
            "yes",
            "yeah",
            "yep",
            "yup",
            "ok",
            "okay",
            "right",
            "sure",
            "alright",
            "hum",
            "hm",
            "hmm",
            "hmmm",
            "mm",
            "mmm",
            "mhm",
            "mh",
            "aha",
            "uh-huh",
            "uhhuh",
            "gotcha",
            "cool",
            "nice",
            "thanks",
        },
        .backchannel_bigrams = &.{
            .{ "got", "it" },
            .{ "uh", "huh" },
            .{ "all", "right" },
        },
    },
};

/// Classifies a short ended utterance transcript according to `lang` (`"fr"`, `"en"`,
/// or `"auto"`/unknown which checks all language tables). Stop words always take priority.
pub fn classify(lang: []const u8, transcript: []const u8) WordVerdict {
    var norm_buf: [256]u8 = undefined;
    const norm = normalizeAscii(transcript, &norm_buf);
    if (norm.len == 0) return .neutral;

    var tokens: [24][]const u8 = undefined;
    var n_tok: usize = 0;
    var it = std.mem.tokenizeScalar(u8, norm, ' ');
    while (it.next()) |raw_tok| {
        const tok = std.mem.trim(u8, raw_tok, "-'");
        if (tok.len == 0) continue;
        if (n_tok >= tokens.len) break;
        tokens[n_tok] = tok;
        n_tok += 1;
    }
    if (n_tok == 0) return .neutral;
    const toks = tokens[0..n_tok];

    // 1. Any explicit stop word/bigram always wins (even if mixed with "oui" or "ok").
    for (language_cues) |cues| {
        if (!langMatches(lang, cues.lang)) continue;
        if (hasStopCue(toks, &cues)) return .stop;
    }

    // 2. Backchannel only if EVERY token in the short utterance is an acknowledgement cue.
    if (allTokensBackchannel(lang, toks)) return .backchannel;
    return .neutral;
}

fn langMatches(requested: []const u8, table_lang: []const u8) bool {
    const tr = std.mem.trim(u8, requested, " \t\r\n");
    if (tr.len == 0 or std.ascii.eqlIgnoreCase(tr, "auto")) return true;
    // Match exact ("fr") or region-tagged ("fr-FR", "en-US").
    if (std.ascii.startsWithIgnoreCase(tr, table_lang)) {
        if (tr.len == table_lang.len) return true;
        if (tr[table_lang.len] == '-' or tr[table_lang.len] == '_') return true;
    }
    // Check if requested matches any known table; if unknown, fall back to checking all tables.
    for (language_cues) |c| {
        if (std.ascii.startsWithIgnoreCase(tr, c.lang) and
            (tr.len == c.lang.len or tr[c.lang.len] == '-' or tr[c.lang.len] == '_'))
        {
            return false;
        }
    }
    return true;
}

fn hasStopCue(toks: []const []const u8, cues: *const LanguageCues) bool {
    for (toks, 0..) |t, i| {
        for (cues.stop_words) |sw| {
            if (std.mem.eql(u8, t, sw)) return true;
        }
        if (i + 1 < toks.len) {
            for (cues.stop_bigrams) |bg| {
                if (std.mem.eql(u8, t, bg[0]) and std.mem.eql(u8, toks[i + 1], bg[1])) return true;
            }
        }
    }
    return false;
}

fn allTokensBackchannel(lang: []const u8, toks: []const []const u8) bool {
    var i: usize = 0;
    while (i < toks.len) {
        var matched_bigram = false;
        if (i + 1 < toks.len) {
            for (language_cues) |cues| {
                if (!langMatches(lang, cues.lang)) continue;
                for (cues.backchannel_bigrams) |bg| {
                    if (std.mem.eql(u8, toks[i], bg[0]) and std.mem.eql(u8, toks[i + 1], bg[1])) {
                        matched_bigram = true;
                        break;
                    }
                }
                if (matched_bigram) break;
            }
        }
        if (matched_bigram) {
            i += 2;
            continue;
        }
        var matched_word = false;
        for (language_cues) |cues| {
            if (!langMatches(lang, cues.lang)) continue;
            for (cues.backchannel_words) |bw| {
                if (std.mem.eql(u8, toks[i], bw)) {
                    matched_word = true;
                    break;
                }
            }
            if (matched_word) break;
        }
        if (!matched_word) return false;
        i += 1;
    }
    return true;
}

/// Lowercases ASCII, folds common French UTF-8 diacritics, normalizes curly apostrophes,
/// and replaces punctuation with single spaces into `out`.
fn normalizeAscii(src: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    var prev_space = true;

    while (i < src.len and n < out.len) {
        const b = src[i];
        if (b < 0x80) {
            const c = std.ascii.toLower(b);
            if ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '\'' or c == '-') {
                out[n] = c;
                n += 1;
                prev_space = false;
            } else if (!prev_space) {
                out[n] = ' ';
                n += 1;
                prev_space = true;
            }
            i += 1;
        } else if (b == 0xC3 and i + 1 < src.len) {
            const folded: ?u8 = switch (src[i + 1]) {
                0x80, 0x82, 0x84, 0xA0, 0xA2, 0xA4 => 'a',
                0x87, 0xA7 => 'c',
                0x88, 0x89, 0x8A, 0x8B, 0xA8, 0xA9, 0xAA, 0xAB => 'e',
                0x8E, 0x8F, 0xAE, 0xAF => 'i',
                0x94, 0x96, 0xB4, 0xB6 => 'o',
                0x99, 0x9B, 0x9C, 0xB9, 0xBB, 0xBC => 'u',
                else => null,
            };
            if (folded) |fc| {
                out[n] = fc;
                n += 1;
                prev_space = false;
            } else if (!prev_space) {
                out[n] = ' ';
                n += 1;
                prev_space = true;
            }
            i += 2;
        } else if (b == 0xE2 and i + 2 < src.len and src[i + 1] == 0x80 and (src[i + 2] == 0x98 or src[i + 2] == 0x99)) {
            // Curly apostrophe ‘ / ’ -> ASCII '
            out[n] = '\'';
            n += 1;
            prev_space = false;
            i += 3;
        } else {
            // Skip other multi-byte UTF-8 punctuation (ellipsis …, guillemets, etc.) as space.
            const step = std.unicode.utf8ByteSequenceLength(b) catch 1;
            i += @min(step, src.len - i);
            if (!prev_space) {
                out[n] = ' ';
                n += 1;
                prev_space = true;
            }
        }
    }
    while (n > 0 and out[n - 1] == ' ') n -= 1;
    return out[0..n];
}

test "#81: barge_words classifies stop words, backchannels, and neutral phrases across languages" {
    // French stop words (always stop)
    try std.testing.expectEqual(WordVerdict.stop, classify("fr", "Non, arrête."));
    try std.testing.expectEqual(WordVerdict.stop, classify("fr", "Stop."));
    try std.testing.expectEqual(WordVerdict.stop, classify("fr", "Attends !"));
    try std.testing.expectEqual(WordVerdict.stop, classify("fr", "Tais-toi."));
    try std.testing.expectEqual(WordVerdict.stop, classify("fr", "Tais toi !"));
    try std.testing.expectEqual(WordVerdict.stop, classify("fr", "Oui, attends."));

    // French backchannels (never stop)
    try std.testing.expectEqual(WordVerdict.backchannel, classify("fr", "Oui."));
    try std.testing.expectEqual(WordVerdict.backchannel, classify("fr", "D'accord."));
    try std.testing.expectEqual(WordVerdict.backchannel, classify("fr", "D’accord."));
    try std.testing.expectEqual(WordVerdict.backchannel, classify("fr", "Hum hum."));
    try std.testing.expectEqual(WordVerdict.backchannel, classify("fr", "OK."));
    try std.testing.expectEqual(WordVerdict.backchannel, classify("fr", "Oui, d'accord !"));

    // English stop & backchannel
    try std.testing.expectEqual(WordVerdict.stop, classify("en", "Hold on!"));
    try std.testing.expectEqual(WordVerdict.stop, classify("en", "No, stop."));
    try std.testing.expectEqual(WordVerdict.backchannel, classify("en", "Uh-huh."));
    try std.testing.expectEqual(WordVerdict.backchannel, classify("en", "Yeah, got it."));

    // Neutral (real speech / unknown phrases defer to probability)
    try std.testing.expectEqual(WordVerdict.neutral, classify("fr", "Oui, raconte-moi une histoire."));
    try std.testing.expectEqual(WordVerdict.neutral, classify("fr", "Bonjour tau, donne-moi un résumé."));
    try std.testing.expectEqual(WordVerdict.neutral, classify("fr", "..."));
}
