//! Streaming sentence/clause splitter, speech sanitizer, and exact UTF-8
//! `heard_bytes` mapper for `tau voice`.
//!
//! Splits streamed assistant tokens into low-latency speakable chunks:
//! - The first chunk flushes early on a clause break (`,` / `—` / `;` / `:` after
//!   20+ bytes) so Time-to-First-Audio stays minimal.
//! - Subsequent chunks flush on sentence boundaries (`.`, `!`, `?`, `\n`), avoiding
//!   false splits inside decimals (`3.14`).
//! - Maps playback position (`played_ms`) back to exact UTF-8 byte offsets in the
//!   original assistant text for `PATCH /sessions/:id/heard` and TUI barge-in cuts.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Expressive TTS vocal style supported by VoXtream3 (`neutrino#105`, `tau#7`).
pub const VoiceStyle = enum {
    neutral,
    warm,
    excited,
    calm,
    serious,

    /// Parses a case-insensitive ASCII style tag name (without surrounding brackets).
    pub fn parse(raw: []const u8) ?VoiceStyle {
        if (std.ascii.eqlIgnoreCase(raw, "neutral")) return .neutral;
        if (std.ascii.eqlIgnoreCase(raw, "warm")) return .warm;
        if (std.ascii.eqlIgnoreCase(raw, "excited")) return .excited;
        if (std.ascii.eqlIgnoreCase(raw, "calm")) return .calm;
        if (std.ascii.eqlIgnoreCase(raw, "serious")) return .serious;
        return null;
    }

    /// Returns the canonical wire name for `neutrino-serve` `/v1/audio/speech{,/stream}`.
    pub fn asStr(self: VoiceStyle) []const u8 {
        return @tagName(self);
    }
};

/// Zero-allocation streaming parser for optional leading `[style]` tags emitted by
/// the voice LLM (`[neutral]`, `[warm]`, `[excited]`, `[calm]`, `[serious]`).
///
/// Buffers up to `max_tag_len` (12) bytes while a leading `[` is open so tags split
/// across SSE deltas (e.g. `"[ca"` + `"lm] "`) are never spoken aloud or leaked into
/// the transcript. Unknown bracketed text (e.g. `"[foo]"`, `"[1]"`) is flushed verbatim.
pub const StyleTagFilter = struct {
    /// Maximum bytes buffered while checking for a leading `[style]` tag.
    pub const max_tag_len: usize = 12;

    active_style: ?VoiceStyle = null,
    pending: [max_tag_len]u8 = undefined,
    pending_len: usize = 0,
    at_segment_start: bool = true,
    skip_leading_space: bool = false,

    /// Resets filter state for a new assistant turn.
    pub fn reset(self: *StyleTagFilter) void {
        self.active_style = null;
        self.pending_len = 0;
        self.at_segment_start = true;
        self.skip_leading_space = false;
    }

    /// Filters `delta` into caller-provided `out` slice with zero heap allocations.
    /// `out.len` must be at least `delta.len + max_tag_len`.
    pub fn pushSlice(self: *StyleTagFilter, delta: []const u8, out: []u8) usize {
        var n: usize = 0;
        for (delta) |c| {
            if (self.skip_leading_space) {
                self.skip_leading_space = false;
                if (c == ' ') continue;
            }
            if (self.pending_len > 0) {
                self.pending[self.pending_len] = c;
                self.pending_len += 1;
                if (c == ']') {
                    if (VoiceStyle.parse(self.pending[1 .. self.pending_len - 1])) |st| {
                        self.active_style = st;
                        self.pending_len = 0;
                        self.at_segment_start = false;
                        self.skip_leading_space = true;
                        continue;
                    }
                    @memcpy(out[n .. n + self.pending_len], self.pending[0..self.pending_len]);
                    n += self.pending_len;
                    self.pending_len = 0;
                    self.at_segment_start = false;
                    continue;
                }
                if (!std.ascii.isAlphabetic(c) or self.pending_len == max_tag_len) {
                    @memcpy(out[n .. n + self.pending_len], self.pending[0..self.pending_len]);
                    n += self.pending_len;
                    self.pending_len = 0;
                    self.at_segment_start = (c == '.' or c == '!' or c == '?' or c == '\n');
                    continue;
                }
                continue;
            }
            if (self.at_segment_start) {
                if (c == '[') {
                    self.pending[0] = '[';
                    self.pending_len = 1;
                    continue;
                }
                if (!isAsciiSpace(c)) {
                    self.at_segment_start = false;
                }
            }
            out[n] = c;
            n += 1;
            if (c == '.' or c == '!' or c == '?' or c == '\n') {
                self.at_segment_start = true;
            }
        }
        return n;
    }

    /// Flushes any unclosed pending bytes verbatim into `out` at end of turn.
    pub fn flushSlice(self: *StyleTagFilter, out: []u8) usize {
        if (self.pending_len == 0) return 0;
        const n = self.pending_len;
        @memcpy(out[0..n], self.pending[0..n]);
        self.pending_len = 0;
        return n;
    }

    /// Appends filtered bytes from `delta` into a reusable `ArrayList(u8)`.
    pub fn pushList(self: *StyleTagFilter, gpa: Allocator, delta: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
        if (delta.len == 0) return;
        const old_len = out.items.len;
        try out.ensureTotalCapacity(gpa, old_len + delta.len + max_tag_len);
        const dst = out.allocatedSlice()[old_len .. old_len + delta.len + max_tag_len];
        const written = self.pushSlice(delta, dst);
        out.items.len = old_len + written;
    }

    /// Flushes any unclosed pending bytes into `out` at end of turn.
    pub fn flushList(self: *StyleTagFilter, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        if (self.pending_len == 0) return;
        const old_len = out.items.len;
        try out.ensureTotalCapacity(gpa, old_len + self.pending_len);
        const dst = out.allocatedSlice()[old_len .. old_len + self.pending_len];
        const written = self.flushSlice(dst);
        out.items.len = old_len + written;
    }
};

/// One speakable TTS chunk paired with its byte range in the original assistant reply.
pub const SpeechChunk = struct {
    /// Cleaned UTF-8 text ready for `POST /v1/audio/speech` (owned).
    text: []u8,
    /// Inclusive byte start in the original assistant text.
    src_start: usize,
    /// Exclusive byte end in the original assistant text.
    src_end: usize,
    /// Optional expressive TTS style active for this chunk (`tau#7`).
    style: ?VoiceStyle = null,

    /// Frees the owned `text` slice.
    pub fn deinit(self: *SpeechChunk, gpa: Allocator) void {
        gpa.free(self.text);
    }
};

/// Incremental token-stream word batcher for `#80` continuous VoXtream3 streaming.
///
/// Emits cleaned word batches after just 2 complete words (or punctuation) so
/// GPU synthesis begins within `~15-25 ms` of TTFT without waiting for a clause
/// or sentence terminator, while keeping `raw` byte offsets 1:1 aligned with
/// the original assistant text.
pub const WordFeeder = struct {
    raw: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    emitted_count: usize = 0,
    current_style: ?VoiceStyle = null,

    /// Releases internal accumulation buffer.
    pub fn deinit(self: *WordFeeder, gpa: Allocator) void {
        self.raw.deinit(gpa);
    }

    /// Resets state for a new stream segment.
    pub fn reset(self: *WordFeeder) void {
        self.raw.clearRetainingCapacity();
        self.cursor = 0;
        self.emitted_count = 0;
        self.current_style = null;
    }

    /// Updates the active expressive TTS style propagated onto emitted chunks.
    pub fn setStyle(self: *WordFeeder, style: ?VoiceStyle) void {
        self.current_style = style;
    }

    /// Feeds one LLM delta and appends any ready word batches to `out`.
    pub fn pushDelta(
        self: *WordFeeder,
        gpa: Allocator,
        delta: []const u8,
        out: *std.ArrayList(SpeechChunk),
    ) Allocator.Error!void {
        if (delta.len == 0) return;
        try self.raw.appendSlice(gpa, delta);

        while (true) {
            const pending = self.raw.items[self.cursor..];
            const split_rel = findWordBatchBoundary(pending, self.emitted_count == 0) orelse break;
            const end = self.cursor + split_rel;
            try self.emitSpan(gpa, self.cursor, end, out);
            self.cursor = end;
        }
    }

    /// Flushes any trailing unspoken words at end of turn or before a tool call.
    pub fn finish(
        self: *WordFeeder,
        gpa: Allocator,
        out: *std.ArrayList(SpeechChunk),
    ) Allocator.Error!void {
        if (self.cursor < self.raw.items.len) {
            try self.emitSpan(gpa, self.cursor, self.raw.items.len, out);
            self.cursor = self.raw.items.len;
        }
    }

    fn emitSpan(
        self: *WordFeeder,
        gpa: Allocator,
        start: usize,
        end: usize,
        out: *std.ArrayList(SpeechChunk),
    ) Allocator.Error!void {
        const span = self.raw.items[start..end];
        if (extractLeadingStyleTag(span)) |st| self.current_style = st;
        const cleaned = try cleanForSpeech(gpa, span);
        if (cleaned.len == 0) {
            gpa.free(cleaned);
            return;
        }
        try out.append(gpa, .{
            .text = cleaned,
            .src_start = start,
            .src_end = end,
            .style = self.current_style,
        });
        self.emitted_count += 1;
    }
};

fn hasUnclosedStyleTag(pending: []const u8) bool {
    const start = if (pending.len > StyleTagFilter.max_tag_len)
        pending.len - StyleTagFilter.max_tag_len
    else
        0;
    var idx = pending.len;
    while (idx > start) {
        idx -= 1;
        if (pending[idx] == ']') return false;
        if (pending[idx] == '[') {
            const tail = pending[idx + 1 ..];
            if (tail.len < StyleTagFilter.max_tag_len - 1) {
                for (tail) |c| {
                    if (!std.ascii.isAlphabetic(c)) return false;
                }
                return true;
            }
            return false;
        }
    }
    return false;
}

fn extractLeadingStyleTag(raw: []const u8) ?VoiceStyle {
    const trimmed = std.mem.trimStart(u8, raw, " \t\r\n");
    if (trimmed.len < 3 or trimmed[0] != '[') return null;
    const close = std.mem.findScalarPos(u8, trimmed, 1, ']') orelse return null;
    if (close >= StyleTagFilter.max_tag_len) return null;
    return VoiceStyle.parse(trimmed[1..close]);
}

/// Common French liaison / proclitic words where splitting before the next word
/// breaks `espeak-ng` French liaisons (`les | experts`, `un | autre`, `très | utile`)
/// or cuts a tight determiner/preposition phrase (`tau#10`).
fn isFrenchLiaisonWord(word: []const u8) bool {
    if (word.len == 0 or word.len > 8) return false;
    var low: [8]u8 = undefined;
    var n: usize = 0;
    for (word) |c| {
        if (c == ',' or c == '.' or c == ';' or c == ':' or c == '!' or c == '?') return false;
        low[n] = std.ascii.toLower(c);
        n += 1;
    }
    const w = low[0..n];
    const table = [_][]const u8{
        "le",    "la",    "les",   "un",   "une",  "des",  "du",          "au",   "aux",
        "de",    "en",    "dans",  "sans", "sous", "chez", "par",         "pour", "sur",
        "avec",  "est",   "sont",  "ont",  "peut", "doit", "faut",        "on",   "nous",
        "vous",  "ils",   "elles", "mon",  "ton",  "son",  "mes",         "tes",  "ses",
        "nos",   "vos",   "leurs", "ce",   "cet",  "ces",  "tr\xc3\xa8s", "plus", "bien",
        "trop",  "tout",  "tous",  "pas",  "ne",   "et",   "ou",          "que",  "qui",
        "petit", "grand", "bon",
    };
    for (table) |entry| {
        if (std.mem.eql(u8, w, entry)) return true;
    }
    return false;
}

fn findWordBatchBoundary(pending: []const u8, is_first: bool) ?usize {
    // Emit micro-clauses (4-8 words, or punctuation after >= 2-3 words) so French
    // liaisons and clause-level intonation in espeak-ng stay natural while keeping TTFA low.
    const target_words: usize = if (is_first) 4 else 8;
    const max_defer_words: usize = target_words + 2;
    const min_bytes: usize = if (is_first) 16 else 32;
    const min_punct_words: usize = if (is_first) 2 else 3;

    // Avoid flushing while inside an incomplete `[mood: ...]` or `[style]` tag.
    if (std.mem.find(u8, pending, "[mood:")) |m_start| {
        if (std.mem.findScalarPos(u8, pending, m_start, ']') == null) return null;
    }
    if (hasUnclosedStyleTag(pending)) return null;

    var words: usize = 0;
    var in_word = false;
    var word_start: usize = 0;
    var i: usize = 0;
    while (i < pending.len) : (i += 1) {
        const c = pending[i];
        const is_sp = isAsciiSpace(c);
        if (!is_sp and !in_word) {
            in_word = true;
            word_start = i;
            words += 1;
        } else if (is_sp and in_word) {
            in_word = false;
            if (words >= target_words and i >= min_bytes) {
                const last_word = pending[word_start..i];
                if (words >= max_defer_words or !isFrenchLiaisonWord(last_word)) {
                    return i + 1;
                }
            }
        }
        if (c == '\n' and i >= 2) return i + 1;
        if ((c == '.' or c == '!' or c == '?' or c == ',' or c == ';' or c == ':') and
            i + 1 < pending.len and isAsciiSpace(pending[i + 1]) and words >= min_punct_words)
        {
            if (c == '.' and i > 0 and std.ascii.isDigit(pending[i - 1]) and i <= 2) continue;
            return i + 1;
        }
    }
    return null;
}

/// Incremental token-stream splitter producing ordered `SpeechChunk`s.
pub const Splitter = struct {
    raw: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    emitted_count: usize = 0,
    current_style: ?VoiceStyle = null,

    /// Releases internal accumulation buffer.
    pub fn deinit(self: *Splitter, gpa: Allocator) void {
        self.raw.deinit(gpa);
    }

    /// Resets state for a new assistant reply.
    pub fn reset(self: *Splitter) void {
        self.raw.clearRetainingCapacity();
        self.cursor = 0;
        self.emitted_count = 0;
        self.current_style = null;
    }

    /// Feeds a streamed assistant text delta and appends any ready chunks to `out`.
    pub fn pushDelta(
        self: *Splitter,
        gpa: Allocator,
        delta: []const u8,
        out: *std.ArrayList(SpeechChunk),
    ) Allocator.Error!void {
        if (delta.len == 0) return;
        try self.raw.appendSlice(gpa, delta);

        while (true) {
            const pending = self.raw.items[self.cursor..];
            const split_rel = findBoundary(pending, self.emitted_count == 0) orelse break;
            const end = self.cursor + split_rel;
            try self.emitSpan(gpa, self.cursor, end, out);
            self.cursor = end;
        }
    }

    /// Flushes any trailing unspoken text at the end of the assistant turn.
    pub fn finish(
        self: *Splitter,
        gpa: Allocator,
        out: *std.ArrayList(SpeechChunk),
    ) Allocator.Error!void {
        if (self.cursor < self.raw.items.len) {
            try self.emitSpan(gpa, self.cursor, self.raw.items.len, out);
            self.cursor = self.raw.items.len;
        }
    }

    fn emitSpan(
        self: *Splitter,
        gpa: Allocator,
        start: usize,
        end: usize,
        out: *std.ArrayList(SpeechChunk),
    ) Allocator.Error!void {
        const span = self.raw.items[start..end];
        if (extractLeadingStyleTag(span)) |st| self.current_style = st;
        const cleaned = try cleanForSpeech(gpa, span);
        if (cleaned.len == 0) {
            gpa.free(cleaned);
            return;
        }
        try out.append(gpa, .{
            .text = cleaned,
            .src_start = start,
            .src_end = end,
            .style = self.current_style,
        });
        self.emitted_count += 1;
    }
};

/// Finds the earliest speakable boundary inside `pending` (returns relative end offset).
fn findBoundary(pending: []const u8, allow_clause: bool) ?usize {
    if (hasUnclosedStyleTag(pending)) return null;
    const min_clause_bytes: usize = 10;
    const min_sentence_bytes: usize = 4;
    const first_chunk_max_words: usize = 6;
    const first_chunk_min_word_bytes: usize = 24;

    var words_seen: usize = 0;
    var in_word = false;
    var i: usize = 0;
    while (i < pending.len) : (i += 1) {
        const c = pending[i];
        const is_sp = isAsciiSpace(c);
        if (!is_sp and !in_word) {
            in_word = true;
            words_seen += 1;
        } else if (is_sp and in_word) {
            in_word = false;
            // Fallback for comma-less first sentences (`#79`): flush after 6 words
            // once at least 24 bytes are buffered so TTFA never stalls on a long clause.
            if (allow_clause and words_seen >= first_chunk_max_words and i >= first_chunk_min_word_bytes) {
                return i;
            }
        }
        // Hard newline boundary.
        if (c == '\n') {
            if (i >= min_sentence_bytes) return i + 1;
            continue;
        }
        // Sentence terminators followed by whitespace (avoid cutting decimals like `3.14`
        // or still-streaming ellipsis `...`).
        if ((c == '.' or c == '!' or c == '?') and i + 1 < pending.len and isAsciiSpace(pending[i + 1])) {
            if (c == '.' and i > 0 and std.ascii.isDigit(pending[i - 1])) {
                // Decimal or numbered list item (`1. `): skip decimal if next non-space isn't alpha,
                // and skip short list prefix (`1. `).
                if (i <= 2) continue;
            }
            if (i >= min_sentence_bytes) return i + 1;
        }
        // First-chunk early clause break (`,`, `;`, `:`, or UTF-8 em-dash `—` = E2 80 94)
        // to minimize Time-to-First-Audio.
        if (allow_clause and i >= min_clause_bytes) {
            if ((c == ',' or c == ';' or c == ':') and i + 1 < pending.len and isAsciiSpace(pending[i + 1])) {
                return i + 1;
            }
            if (c == 0xE2 and i + 3 < pending.len and pending[i + 1] == 0x80 and (pending[i + 2] == 0x94 or pending[i + 2] == 0x93) and isAsciiSpace(pending[i + 3])) {
                return i + 3;
            }
        }
    }
    return null;
}

fn isAsciiSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

/// Strips inline markdown markers (`**`, `__`, `` ` ``, `#`, leading bullets,
/// fenced code blocks, markdown link URLs, bare `http(s)://` URLs, and
/// `[mood: ...]` / `[style]` control tags) so TTS receives clean spoken prose (`tau#10`).
pub fn cleanForSpeech(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len);

    var i: usize = 0;
    var at_line_start = true;
    while (i < raw.len) {
        // Skip fenced code blocks (```...```) so code syntax is never read aloud.
        if (std.mem.startsWith(u8, raw[i..], "```")) {
            if (std.mem.findPos(u8, raw, i + 3, "```")) |close_fence| {
                i = close_fence + 3;
            } else {
                break;
            }
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                try out.append(gpa, ' ');
            }
            continue;
        }
        // Strip `[mood: ...]` and known `[style]` control tags (`tau#7`),
        // collapse Markdown links `[label](url)` to `label`, leaving unknown `[foo]` intact.
        if (raw[i] == '[') {
            if (std.mem.startsWith(u8, raw[i..], "[mood:")) {
                if (std.mem.findScalarPos(u8, raw, i + 1, ']')) |close| {
                    i = close + 1;
                    continue;
                }
            } else if (std.mem.findScalarPos(u8, raw, i + 1, ']')) |close| {
                if (close - i < StyleTagFilter.max_tag_len and VoiceStyle.parse(raw[i + 1 .. close]) != null) {
                    i = close + 1;
                    continue;
                }
                if (close + 1 < raw.len and raw[close + 1] == '(') {
                    if (std.mem.findScalarPos(u8, raw, close + 2, ')')) |url_close| {
                        const label = raw[i + 1 .. close];
                        if (label.len > 0) {
                            try out.appendSlice(gpa, label);
                        }
                        i = url_close + 1;
                        at_line_start = false;
                        continue;
                    }
                }
            }
        }
        // Omit bare `http://` or `https://` URLs so TTS does not spell out web addresses.
        if (std.mem.startsWith(u8, raw[i..], "https://") or std.mem.startsWith(u8, raw[i..], "http://")) {
            while (i < raw.len and !isAsciiSpace(raw[i]) and raw[i] != ')' and raw[i] != ']') : (i += 1) {}
            continue;
        }
        if (at_line_start) {
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '#' or raw[i] == '>')) {
                i += 1;
            }
            if (i + 1 < raw.len and (raw[i] == '-' or raw[i] == '*') and raw[i + 1] == ' ') {
                i += 2;
            }
            at_line_start = false;
            if (i >= raw.len) break;
        }
        const c = raw[i];
        if (c == '\n' or c == '\r') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                try out.append(gpa, ' ');
            }
            at_line_start = true;
            i += 1;
            continue;
        }
        if (c == '*' or c == '`' or c == '_') {
            i += 1;
            continue;
        }
        if (c == ' ' or c == '\t') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                try out.append(gpa, ' ');
            }
            i += 1;
            continue;
        }
        try out.append(gpa, c);
        i += 1;
    }

    // Trim trailing spaces.
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    return out.toOwnedSlice(gpa);
}

/// Recorded playback timing for one spoken chunk.
pub const SpokenSpan = struct {
    src_start: usize,
    src_end: usize,
    audio_start_ms: u64,
    audio_end_ms: u64,
};

/// Maps live playback time (`played_ms`) back to an exact UTF-8 byte offset inside
/// the assistant reply text (`PATCH /sessions/:id/heard`).
pub const HeardMapper = struct {
    spans: std.ArrayList(SpokenSpan) = .empty,

    /// Releases recorded spans.
    pub fn deinit(self: *HeardMapper, gpa: Allocator) void {
        self.spans.deinit(gpa);
    }

    /// Clears recorded spans for a new assistant turn.
    pub fn reset(self: *HeardMapper) void {
        self.spans.clearRetainingCapacity();
    }

    /// Appends or updates the timing window of a spoken chunk.
    pub fn record(self: *HeardMapper, gpa: Allocator, span: SpokenSpan) Allocator.Error!void {
        try self.spans.append(gpa, span);
    }

    /// Computes the exact UTF-8 char-boundary byte offset heard at `played_ms`.
    pub fn heardBytesAt(self: *const HeardMapper, raw_text: []const u8, played_ms: u64) usize {
        if (raw_text.len == 0 or played_ms == 0 or self.spans.items.len == 0) return 0;
        for (self.spans.items) |sp| {
            if (played_ms <= sp.audio_start_ms) {
                return floorUtf8Boundary(raw_text, @min(sp.src_start, raw_text.len));
            }
            if (played_ms < sp.audio_end_ms) {
                const dur = sp.audio_end_ms - sp.audio_start_ms;
                const pos = played_ms - sp.audio_start_ms;
                const span_bytes = if (sp.src_end > sp.src_start) sp.src_end - sp.src_start else 0;
                const interp = sp.src_start + @as(usize, @intCast(@divTrunc(@as(u128, span_bytes) * pos, dur)));
                return floorUtf8Boundary(raw_text, @min(interp, raw_text.len));
            }
        }
        const last = self.spans.items[self.spans.items.len - 1];
        return floorUtf8Boundary(raw_text, @min(last.src_end, raw_text.len));
    }
};

/// Floors `byte_idx` down to a valid UTF-8 codepoint boundary inside `text`.
pub fn floorUtf8Boundary(text: []const u8, byte_idx: usize) usize {
    var idx = @min(byte_idx, text.len);
    while (idx > 0 and idx < text.len and (text[idx] & 0xC0) == 0x80) {
        idx -= 1;
    }
    return idx;
}

test "Splitter flushes first clause early then full sentences without splitting decimals" {
    const gpa = std.testing.allocator;
    var sp: Splitter = .{};
    defer sp.deinit(gpa);
    var chunks: std.ArrayList(SpeechChunk) = .empty;
    defer {
        for (chunks.items) |*c| c.deinit(gpa);
        chunks.deinit(gpa);
    }

    try sp.pushDelta(gpa, "Eh bien oui, je suis surtout là, pour répondre à 3.14 questions. Et ensuite ? Voilà", &chunks);
    try std.testing.expectEqual(@as(usize, 3), chunks.items.len);
    try std.testing.expectEqualStrings("Eh bien oui,", chunks.items[0].text);
    try std.testing.expectEqualStrings("je suis surtout là, pour répondre à 3.14 questions.", chunks.items[1].text);
    try std.testing.expectEqualStrings("Et ensuite ?", chunks.items[2].text);

    try sp.finish(gpa, &chunks);
    try std.testing.expectEqual(@as(usize, 4), chunks.items.len);
    try std.testing.expectEqualStrings("Voilà", chunks.items[3].text);
}

test "Splitter flushes long comma-less first sentence after 6 words" {
    const gpa = std.testing.allocator;
    var sp: Splitter = .{};
    defer sp.deinit(gpa);
    var chunks: std.ArrayList(SpeechChunk) = .empty;
    defer {
        for (chunks.items) |*c| c.deinit(gpa);
        chunks.deinit(gpa);
    }

    try sp.pushDelta(gpa, "Le noyau Linux est le cœur du système d'exploitation. Il gère tout.", &chunks);
    try std.testing.expectEqual(@as(usize, 2), chunks.items.len);
    try std.testing.expectEqualStrings("Le noyau Linux est le cœur", chunks.items[0].text);
    try std.testing.expectEqualStrings("du système d'exploitation.", chunks.items[1].text);
}

test "WordFeeder flushes micro-clauses (4-8 words or punctuation) and preserves French liaisons" {
    const gpa = std.testing.allocator;
    var wf: WordFeeder = .{};
    defer wf.deinit(gpa);
    var chunks: std.ArrayList(SpeechChunk) = .empty;
    defer {
        for (chunks.items) |*c| c.deinit(gpa);
        chunks.deinit(gpa);
    }

    // "est" (word 4) and "le" (word 5) are French proclitics/liaison words -> deferred to "cœur" (word 6).
    try wf.pushDelta(gpa, "Le noyau Linux est le cœur du système d'exploitation moderne.", &chunks);
    try std.testing.expect(chunks.items.len >= 1);
    try std.testing.expectEqualStrings("Le noyau Linux est le cœur", chunks.items[0].text);
    try wf.finish(gpa, &chunks);
    try std.testing.expect(chunks.items[chunks.items.len - 1].src_end == "Le noyau Linux est le cœur du système d'exploitation moderne.".len);

    // Explicit liaison test: "les" at word 4 must stay attached to "experts".
    var wf2: WordFeeder = .{};
    defer wf2.deinit(gpa);
    var c2: std.ArrayList(SpeechChunk) = .empty;
    defer {
        for (c2.items) |*c| c.deinit(gpa);
        c2.deinit(gpa);
    }
    try wf2.pushDelta(gpa, "Voici comment charger les experts rapidement en mémoire.", &c2);
    try std.testing.expect(c2.items.len >= 1);
    try std.testing.expectEqualStrings("Voici comment charger les experts", c2.items[0].text);
}

test "cleanForSpeech strips markdown, code fences, links, bare URLs and mood tags" {
    const gpa = std.testing.allocator;
    const s = try cleanForSpeech(gpa, "[mood: cheerful] **Salut** `tau` !\n- Point un\nVoir [la doc](https://example.com/a) et https://foo.bar/baz ```zig\nconst x = 1;\n``` ok.");
    defer gpa.free(s);
    try std.testing.expectEqualStrings("Salut tau ! Point un Voir la doc et ok.", s);
}

test "HeardMapper interpolates playback time on valid UTF-8 boundaries" {
    const gpa = std.testing.allocator;
    const txt = "Bonjour, j'étais prêt à répondre.";
    var hm: HeardMapper = .{};
    defer hm.deinit(gpa);
    try hm.record(gpa, .{ .src_start = 0, .src_end = txt.len, .audio_start_ms = 0, .audio_end_ms = 2000 });

    const mid = hm.heardBytesAt(txt, 1000);
    try std.testing.expect(mid > 0 and mid < txt.len);
    // Must land on a valid UTF-8 start byte (never a 10xxxxxx continuation byte).
    try std.testing.expect((txt[mid] & 0xC0) != 0x80);
    try std.testing.expectEqual(@as(usize, 0), hm.heardBytesAt(txt, 0));
    try std.testing.expectEqual(txt.len, hm.heardBytesAt(txt, 3000));
}

test "StyleTagFilter parses complete, split, mid-turn, and unknown tags with zero allocations" {
    var f: StyleTagFilter = .{};
    var out_buf: [256]u8 = undefined;

    // 1. Complete tag at turn start.
    const n1 = f.pushSlice("[warm] Salut ! ", &out_buf);
    try std.testing.expectEqual(VoiceStyle.warm, f.active_style.?);
    try std.testing.expectEqualStrings("Salut ! ", out_buf[0..n1]);

    // 2. Mid-turn style shift split across SSE deltas (`[ca` + `lm] `).
    const n2a = f.pushSlice("[ca", &out_buf);
    try std.testing.expectEqual(@as(usize, 0), n2a);
    try std.testing.expectEqual(VoiceStyle.warm, f.active_style.?);
    const n2b = f.pushSlice("lm] Tout va bien.", &out_buf);
    try std.testing.expectEqual(VoiceStyle.calm, f.active_style.?);
    try std.testing.expectEqualStrings("Tout va bien.", out_buf[0..n2b]);

    // 3. Unknown bracketed text preserved verbatim without changing active_style.
    const n3 = f.pushSlice(" [foo] garde ça.", &out_buf);
    try std.testing.expectEqual(VoiceStyle.calm, f.active_style.?);
    try std.testing.expectEqualStrings(" [foo] garde ça.", out_buf[0..n3]);

    // 4. Unclosed tag at end-of-turn flushed verbatim.
    const n4 = f.pushSlice(" [exci", &out_buf);
    try std.testing.expectEqualStrings(" ", out_buf[0..n4]);
    const n5 = f.flushSlice(&out_buf);
    try std.testing.expectEqualStrings("[exci", out_buf[0..n5]);
}

test "WordFeeder propagates style across split deltas and preserves unknown brackets" {
    const gpa = std.testing.allocator;
    var filter: StyleTagFilter = .{};
    var filtered: std.ArrayList(u8) = .empty;
    defer filtered.deinit(gpa);
    var wf: WordFeeder = .{};
    defer wf.deinit(gpa);
    var chunks: std.ArrayList(SpeechChunk) = .empty;
    defer {
        for (chunks.items) |*c| c.deinit(gpa);
        chunks.deinit(gpa);
    }

    const deltas = [_][]const u8{ "[ser", "ious] Le ", "build passe ", "sur [test] ", "sans erreur." };
    for (deltas) |d| {
        filtered.clearRetainingCapacity();
        try filter.pushList(gpa, d, &filtered);
        wf.setStyle(filter.active_style);
        if (filtered.items.len > 0) {
            try wf.pushDelta(gpa, filtered.items, &chunks);
        }
    }
    filtered.clearRetainingCapacity();
    try filter.flushList(gpa, &filtered);
    if (filtered.items.len > 0) try wf.pushDelta(gpa, filtered.items, &chunks);
    try wf.finish(gpa, &chunks);

    try std.testing.expect(chunks.items.len >= 1);
    try std.testing.expectEqual(VoiceStyle.serious, chunks.items[0].style.?);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(gpa);
    for (chunks.items, 0..) |c, i| {
        if (i > 0) try joined.append(gpa, ' ');
        try joined.appendSlice(gpa, c.text);
    }
    try std.testing.expectEqualStrings("Le build passe sur [test] sans erreur.", joined.items);
}
