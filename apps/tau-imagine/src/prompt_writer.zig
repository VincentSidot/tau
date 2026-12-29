//! Dedicated per-model prompt writer (`POST /complete` with the target model's
//! official guide as system prompt), verbatim quoted-text verification with
//! 1 retry + fallback, and `(brief, model, guide)` prompt cache (`#61`).

const std = @import("std");
const dc = @import("daemon_client.zig");
const dstore = @import("director_store.zig");
const iprefs = @import("image_prefs.zig");
const guides = @import("guides.zig");
const ideo_lint = @import("ideogram_lint.zig");

const Allocator = std.mem.Allocator;

/// Cached written prompt keyed by `(brief, model, guide_id, guide_version, is_edit)`.
pub const CachedPrompt = struct {
    key_hash: u64,
    prompt: []u8,
    aspect: ?[]u8 = null,
    guide_id: []u8,
    guide_version: []u8,

    /// Releases owned strings.
    pub fn deinit(self: *CachedPrompt, gpa: Allocator) void {
        gpa.free(self.prompt);
        if (self.aspect) |a| gpa.free(a);
        gpa.free(self.guide_id);
        gpa.free(self.guide_version);
    }
};

/// Bounded per-session prompt writer cache (`#61`).
pub const PromptCache = struct {
    entries: std.ArrayList(CachedPrompt) = .empty,

    /// Releases all cached entries.
    pub fn deinit(self: *PromptCache, gpa: Allocator) void {
        for (self.entries.items) |*e| e.deinit(gpa);
        self.entries.deinit(gpa);
    }

    fn find(self: *const PromptCache, h: u64) ?*const CachedPrompt {
        for (self.entries.items) |*e| {
            if (e.key_hash == h) return e;
        }
        return null;
    }

    fn put(self: *PromptCache, gpa: Allocator, entry: CachedPrompt) Allocator.Error!void {
        if (self.entries.items.len >= 32) {
            var old = self.entries.orderedRemove(0);
            old.deinit(gpa);
        }
        try self.entries.append(gpa, entry);
    }
};

/// Result returned by `writePrompt`.
pub const WrittenPrompt = struct {
    prompt: []u8,
    aspect: ?[]u8 = null,
    guide_id: []u8,
    guide_version: []u8,
    used_cache: bool = false,
    /// True when the prompt writer failed/was cut and fell back to using the raw brief verbatim (`#116`).
    used_fallback: bool = false,
    /// Non-null when a strict `json_bbox` prompt could not be written validly after retry (`#112`).
    failure_reason: ?[]u8 = null,

    /// Releases all owned strings.
    pub fn deinit(self: *WrittenPrompt, gpa: Allocator) void {
        gpa.free(self.prompt);
        if (self.aspect) |a| gpa.free(a);
        gpa.free(self.guide_id);
        gpa.free(self.guide_version);
        if (self.failure_reason) |fr| gpa.free(fr);
    }
};

/// Input bundle passed to `writePrompt`.
pub const WriteRequest = struct {
    /// Thread session ID used to resolve the live thread LLM model (`#111`).
    session_id: []const u8 = "",
    brief: []const u8,
    model_id: ?[]const u8 = null,
    aspect_hint: ?[]const u8 = null,
    is_edit: bool = false,
    /// Optional primary iteration index being edited (used to load prior Ideogram JSON if present, `#112`).
    primary_source_iter: ?u32 = null,
    /// Optional explicit prior Ideogram JSON of the source image (`#112`; overrides artifact lookup).
    previous_prompt_json: ?[]const u8 = null,
    transparent: bool = false,
    loras: []const iprefs.LoraRef = &.{},
    checklist: []const dstore.ChecklistItem = &.{},
    edit_images: []const []const u8 = &.{},
};

/// Thinking token budget for the prompt writer (`#123`: caps verbose `<think>` essays).
pub const writer_thinking_budget_tokens: u32 = 600;

/// Expands a short `brief` using the resolved model's official guide via a separate
/// ephemeral `POST /complete` call. Verifies every quoted text from `brief`/`checklist`
/// appears verbatim and, for `json_bbox` models (`#112`), enforces `json_schema` +
/// `max_tokens = 4096` + full `lintAndNormalizeStrict` with 1 all-faults retry,
/// never caching invalid output and never falling back to raw prose.
pub fn writePrompt(
    gpa: Allocator,
    io: std.Io,
    backend: dc.Backend,
    caps: *const dc.CapabilitiesInfo,
    guides_dir: ?[]const u8,
    cache: *PromptCache,
    req: WriteRequest,
) Allocator.Error!WrittenPrompt {
    var guide = try guides.resolveGuideForModel(gpa, io, guides_dir, caps, req.model_id, req.is_edit);
    defer guide.deinit();

    const is_json_bbox = caps.isJsonBboxModel(req.model_id);
    const resolved_model = caps.findModel(req.model_id);
    const model_label: []const u8 = if (resolved_model) |m| m.id else (req.model_id orelse "auto");

    // `#112`: For `json_bbox` edits, load the source iteration's prior Ideogram JSON if one exists.
    var prev_ver_opt: ?dstore.OwnedVersion = null;
    defer if (prev_ver_opt) |*pv| pv.deinit();
    var prev_json: ?[]const u8 = null;
    if (req.previous_prompt_json) |pj| {
        const pt = std.mem.trim(u8, pj, " \t\r\n");
        if (pt.len > 0 and pt[0] == '{') prev_json = pt;
    } else if (req.is_edit and is_json_bbox) {
        if (req.primary_source_iter) |iter_n| {
            if (iter_n > 0) {
                prev_ver_opt = try dstore.loadVersionRecord(gpa, backend, req.session_id, iter_n);
                if (prev_ver_opt) |pv| {
                    const pt = std.mem.trim(u8, pv.record.prompt, " \t\r\n");
                    if (pt.len > 0 and pt[0] == '{') prev_json = pt;
                }
            }
        }
    }

    const cache_key = computeCacheKey(
        req.brief,
        model_label,
        guide.doc.id,
        guide.doc.version,
        req.is_edit,
        req.transparent,
        prev_json orelse "",
    );

    if (cache.find(cache_key)) |hit| {
        return .{
            .prompt = try gpa.dupe(u8, hit.prompt),
            .aspect = if (hit.aspect) |a| try gpa.dupe(u8, a) else null,
            .guide_id = try gpa.dupe(u8, hit.guide_id),
            .guide_version = try gpa.dupe(u8, hit.guide_version),
            .used_cache = true,
            .used_fallback = false,
        };
    }

    var required_quotes: std.ArrayList([]const u8) = .empty;
    defer required_quotes.deinit(gpa);
    try extractQuotedTexts(gpa, req.brief, &required_quotes);
    // `#118`: Transparent overlay layers describe ONLY the layer — never inject the plan's
    // scene checklist (which describes the underlying picture and causes opaque backgrounds).
    if (!req.transparent) {
        for (req.checklist) |item| {
            try extractQuotedTexts(gpa, item.text, &required_quotes);
        }
    }

    const base_user_msg = try buildWriterUserPrompt(gpa, caps, req, is_json_bbox, prev_json, required_quotes.items);
    defer gpa.free(base_user_msg);

    var attempt: u32 = 0;
    var retry_msg: ?[]u8 = null;
    defer if (retry_msg) |rm| gpa.free(rm);
    var last_failure: ?[]u8 = null;
    errdefer if (last_failure) |lf| gpa.free(lf);

    const writer_max_tokens: u32 = 4096;
    while (attempt < 2) : (attempt += 1) {
        const user_msg = retry_msg orelse base_user_msg;
        var comp_reply = backend.completeDetailedForSession(gpa, req.session_id, .{
            .system = guide.doc.body,
            .prompt = user_msg,
            .images = req.edit_images,
            .reasoning_effort = "low",
            .thinking_budget_tokens = writer_thinking_budget_tokens,
            .max_tokens = writer_max_tokens,
            .response_format_json = if (is_json_bbox) ideo_lint.writer_response_format_json else null,
        }) catch |err| {
            if (is_json_bbox) {
                if (last_failure) |old| gpa.free(old);
                last_failure = try gpa.print("prompt writer completion failed ({t})", .{err});
            }
            break;
        };
        defer comp_reply.deinit(gpa);
        const reply = comp_reply.content;

        var attempt_faults: std.ArrayList([]u8) = .empty;
        defer {
            for (attempt_faults.items) |f| gpa.free(f);
            attempt_faults.deinit(gpa);
        }

        var final_prompt: ?[]u8 = null;
        defer if (final_prompt) |fp| gpa.free(fp);
        var out_aspect: ?[]u8 = null;
        defer if (out_aspect) |a| gpa.free(a);

        // `#116`: A reply cut at `max_tokens` (`finish_reason == "length"` or `completion_tokens >= max_tokens`)
        // is never accepted as a prompt and never cached.
        if (comp_reply.wasTruncated(writer_max_tokens)) {
            try attempt_faults.append(gpa, try gpa.print(
                "reply was cut at {d} tokens; keep reasoning short and return one complete, concise prompt",
                .{writer_max_tokens},
            ));
        } else {
            var parsed_res = try parseWriterReply(gpa, reply, is_json_bbox);
            switch (parsed_res) {
                .ok => |*pw| {
                    defer pw.deinit(gpa);
                    var cand = try gpa.dupe(u8, pw.prompt);
                    errdefer gpa.free(cand);

                    if (is_json_bbox) {
                        var lint = try ideo_lint.lintAndNormalizeStrict(gpa, cand);
                        defer lint.deinit(gpa);
                        if (!lint.valid) {
                            try attempt_faults.append(gpa, try gpa.dupe(u8, lint.message));
                        } else if (lint.normalized_json) |nj| {
                            gpa.free(cand);
                            cand = try gpa.dupe(u8, nj);
                        }
                    } else if (cand.len > 0 and cand[0] == '{') {
                        var lint = try ideo_lint.lintAndNormalize(gpa, cand);
                        defer lint.deinit(gpa);
                        if (lint.valid) {
                            if (lint.normalized_json) |nj| {
                                gpa.free(cand);
                                cand = try gpa.dupe(u8, nj);
                            }
                        }
                    }

                    for (required_quotes.items) |qt| {
                        if (std.mem.find(u8, cand, qt) == null) {
                            try attempt_faults.append(gpa, try gpa.print("missing exact quoted string \"{s}\" (must appear verbatim)", .{qt}));
                        }
                    }

                    if (attempt_faults.items.len == 0) {
                        final_prompt = cand;
                        out_aspect = if (pw.aspect) |a| try gpa.dupe(u8, a) else null;
                    } else {
                        gpa.free(cand);
                    }
                },
                .err => |parse_err| {
                    try attempt_faults.append(gpa, parse_err);
                },
            }
        }

        if (attempt_faults.items.len == 0 and final_prompt != null) {
            const fp = final_prompt.?;
            final_prompt = null;
            errdefer gpa.free(fp);
            const oa = out_aspect;
            out_aspect = null;
            errdefer if (oa) |a| gpa.free(a);
            try cache.put(gpa, .{
                .key_hash = cache_key,
                .prompt = try gpa.dupe(u8, fp),
                .aspect = if (oa) |a| try gpa.dupe(u8, a) else null,
                .guide_id = try gpa.dupe(u8, guide.doc.id),
                .guide_version = try gpa.dupe(u8, guide.doc.version),
            });
            if (last_failure) |lf| gpa.free(lf);
            return .{
                .prompt = fp,
                .aspect = oa,
                .guide_id = try gpa.dupe(u8, guide.doc.id),
                .guide_version = try gpa.dupe(u8, guide.doc.version),
                .used_cache = false,
                .used_fallback = false,
            };
        }

        // Never cache invalid output! Join ALL faults for the single retry (or final error).
        var joined: std.ArrayList(u8) = .empty;
        errdefer joined.deinit(gpa);
        for (attempt_faults.items, 0..) |f, fi| {
            if (fi > 0) try joined.append(gpa, '\n');
            try joined.appendSlice(gpa, f);
        }
        if (last_failure) |old| gpa.free(old);
        last_failure = try joined.toOwnedSlice(gpa);

        if (attempt == 0) {
            var mb: std.ArrayList(u8) = .empty;
            defer mb.deinit(gpa);
            try mb.print(gpa, "{s}\n\nRETRY REQUIRED — your previous reply failed validation. Fix EVERY SINGLE ONE of these faults in one complete valid JSON response:\n{s}\n", .{
                base_user_msg,
                last_failure.?,
            });
            if (retry_msg) |old| gpa.free(old);
            retry_msg = try mb.toOwnedSlice(gpa);
        }
    }

    // `#112`: For `json_bbox` models, NEVER cache and NEVER fall back to raw prose/brief!
    if (is_json_bbox) {
        const reason = last_failure orelse try gpa.dupe(u8, "could not write a valid Ideogram JSON prompt after retry");
        last_failure = null;
        errdefer gpa.free(reason);
        return .{
            .prompt = try gpa.dupe(u8, ""),
            .aspect = null,
            .guide_id = try gpa.dupe(u8, guide.doc.id),
            .guide_version = try gpa.dupe(u8, guide.doc.version),
            .used_cache = false,
            .used_fallback = false,
            .failure_reason = reason,
        };
    }

    if (last_failure) |lf| gpa.free(lf);
    // Natural-text fallback: use the original brief verbatim so no requested text is ever lost.
    return .{
        .prompt = try gpa.dupe(u8, req.brief),
        .aspect = if (req.aspect_hint) |a| try gpa.dupe(u8, a) else null,
        .guide_id = try gpa.dupe(u8, guide.doc.id),
        .guide_version = try gpa.dupe(u8, guide.doc.version),
        .used_cache = false,
        .used_fallback = true,
    };
}

/// Extracts every non-empty quoted literal string from `text` across straight `"..."`,
/// French guillemets `« ... »`, and typographic curly quotes `“...”` / `‘...’` (`#61`, `#65`).
pub fn extractQuotedTexts(gpa: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    const QuotePair = struct {
        open: []const u8,
        close: []const u8,
        trim_french_space: bool = false,
    };
    const pairs = [_]QuotePair{
        .{ .open = "\"", .close = "\"" },
        .{ .open = "\xC2\xAB", .close = "\xC2\xBB", .trim_french_space = true }, // « »
        .{ .open = "\xE2\x80\x9C", .close = "\xE2\x80\x9D" }, // “ ”
        .{ .open = "\xE2\x80\x98", .close = "\xE2\x80\x99" }, // ‘ ’
    };

    var i: usize = 0;
    while (i < text.len) {
        var matched = false;
        for (pairs) |pair| {
            if (std.mem.startsWith(u8, text[i..], pair.open)) {
                const start = i + pair.open.len;
                if (std.mem.findPos(u8, text, start, pair.close)) |end_idx| {
                    var slice = text[start..end_idx];
                    if (pair.trim_french_space) {
                        slice = trimFrenchQuoteSpaces(slice);
                    }
                    if (slice.len > 0) {
                        var dup = false;
                        for (out.items) |existing| {
                            if (std.mem.eql(u8, existing, slice)) {
                                dup = true;
                                break;
                            }
                        }
                        if (!dup) try out.append(gpa, slice);
                    }
                    i = end_idx + pair.close.len;
                    matched = true;
                    break;
                }
            }
        }
        if (!matched) i += 1;
    }
}

fn trimFrenchQuoteSpaces(raw: []const u8) []const u8 {
    var s = raw;
    while (s.len > 0) {
        if (s[0] == ' ' or s[0] == '\t') {
            s = s[1..];
        } else if (std.mem.startsWith(u8, s, "\xC2\xA0")) { // NBSP
            s = s[2..];
        } else if (std.mem.startsWith(u8, s, "\xE2\x80\xAF")) { // NNBSP
            s = s[3..];
        } else break;
    }
    while (s.len > 0) {
        if (s[s.len - 1] == ' ' or s[s.len - 1] == '\t') {
            s = s[0 .. s.len - 1];
        } else if (std.mem.endsWith(u8, s, "\xC2\xA0")) {
            s = s[0 .. s.len - 2];
        } else if (std.mem.endsWith(u8, s, "\xE2\x80\xAF")) {
            s = s[0 .. s.len - 3];
        } else break;
    }
    return s;
}

fn buildWriterUserPrompt(
    gpa: Allocator,
    caps: *const dc.CapabilitiesInfo,
    req: WriteRequest,
    is_json_bbox: bool,
    prev_json: ?[]const u8,
    quotes: []const []const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "Brief:\n{s}\n", .{req.brief});
    if (req.is_edit and is_json_bbox) {
        if (prev_json) |pj| {
            try out.print(gpa, "\nPrevious Ideogram JSON of the source image (start from it, keep unchanged elements intact, and update only what the edit brief changes):\n{s}\n", .{pj});
        } else {
            try out.appendSlice(gpa, "\nSource image is a photo with no previous Ideogram JSON: inspect the attached picture directly and describe the complete edited result (what stays in place and what the brief changes), using at most 8 elements.\n");
        }
    }
    if (req.aspect_hint) |asp| {
        if (iprefs.isExplicit(asp)) try out.print(gpa, "\nRequested aspect: {s}\n", .{asp});
    }
    if (req.transparent) {
        try out.appendSlice(gpa,
            \\
            \\Transparency: RGBA transparent overlay layer ONLY.
            \\- Describe ONLY the isolated foreground elements to draw on a fully transparent (empty alpha=0) background.
            \\- NEVER mention, describe, or reference any underlying picture, background scene, buildings, sky, lighting, or camera — not even to say they stay unchanged or are omitted (image models render what they read and turn the layer opaque).
            \\- Avoid negative phrasing that names background objects; describe only the foreground graphics/subject floating on an empty transparent canvas.
            \\
        );
    }
    if (!req.transparent and req.checklist.len > 0) {
        try out.appendSlice(gpa, "\nChecklist:\n");
        for (req.checklist) |item| try out.print(gpa, "- [{s}] {s}\n", .{ item.id, item.text });
    }
    if (quotes.len > 0) {
        try out.appendSlice(gpa, "\nExact texts to render verbatim (letter for letter):\n");
        for (quotes) |q| try out.print(gpa, "- \"{s}\"\n", .{q});
    }
    if (req.loras.len > 0) {
        var wrote_tw = false;
        for (req.loras) |lr| {
            const info = caps.findLora(lr.id) orelse continue;
            for (info.trigger_words) |tw| {
                if (!wrote_tw) {
                    try out.appendSlice(gpa, "\nLoRA trigger words to weave in naturally: ");
                    wrote_tw = true;
                } else {
                    try out.appendSlice(gpa, ", ");
                }
                try out.appendSlice(gpa, tw);
            }
        }
        if (wrote_tw) try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

const ParsedWriter = struct {
    prompt: []u8,
    aspect: ?[]u8 = null,

    fn deinit(self: *ParsedWriter, gpa: Allocator) void {
        gpa.free(self.prompt);
        if (self.aspect) |a| gpa.free(a);
    }
};

const ParseWriterOutcome = union(enum) {
    ok: ParsedWriter,
    err: []u8,
};

fn parseWriterReply(gpa: Allocator, raw: []const u8, strict_json_bbox: bool) Allocator.Error!ParseWriterOutcome {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, s, "```")) {
        if (std.mem.findScalar(u8, s, '\n')) |nl| s = s[nl + 1 ..];
        s = std.mem.trimEnd(u8, s, " \t\r\n");
        if (std.mem.endsWith(u8, s, "```")) s = s[0 .. s.len - 3];
        s = std.mem.trim(u8, s, " \t\r\n");
    }
    if (s.len == 0) {
        return .{ .err = try gpa.dupe(u8, "empty reply from prompt writer") };
    }

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, s, .{}) catch {
        if (strict_json_bbox) {
            return .{ .err = try gpa.dupe(u8, "invalid or truncated JSON reply (must be a complete JSON object {\"prompt\": {...}, \"aspect\": ...})") };
        }
        // Natural-text fallback: if model returned plain prose directly, use it.
        return .{ .ok = .{ .prompt = try gpa.dupe(u8, s) } };
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .err = try gpa.dupe(u8, "prompt writer reply must be a JSON object") };
    }

    const obj = parsed.value.object;
    const prompt_str: []u8 = if (obj.get("prompt")) |pv| switch (pv) {
        .string => |st| try gpa.dupe(u8, std.mem.trim(u8, st, " \t\r\n")),
        .object => try std.json.Stringify.valueAlloc(gpa, pv, .{}),
        else => return .{ .err = try gpa.dupe(u8, "prompt writer reply 'prompt' field must be an object or string") },
    } else if (strict_json_bbox and (obj.get("compositional_deconstruction") != null or obj.get("high_level_description") != null or obj.get("style_description") != null))
        try std.json.Stringify.valueAlloc(gpa, parsed.value, .{})
    else
        return .{ .err = try gpa.dupe(u8, "prompt writer reply JSON missing 'prompt' field") };

    if (prompt_str.len == 0) {
        gpa.free(prompt_str);
        return .{ .err = try gpa.dupe(u8, "prompt writer reply contained empty 'prompt'") };
    }
    errdefer gpa.free(prompt_str);

    var asp_opt: ?[]u8 = null;
    if (obj.get("aspect")) |av| {
        if (av == .string and iprefs.isExplicit(av.string)) {
            asp_opt = try gpa.dupe(u8, av.string);
        }
    }
    return .{ .ok = .{ .prompt = prompt_str, .aspect = asp_opt } };
}

fn computeCacheKey(
    brief: []const u8,
    model: []const u8,
    guide_id: []const u8,
    guide_ver: []const u8,
    is_edit: bool,
    transparent: bool,
    prev_json: []const u8,
) u64 {
    var h = std.hash.Wyhash.init(0x61_61_0001);
    h.update(brief);
    h.update("\x00");
    h.update(model);
    h.update("\x00");
    h.update(guide_id);
    h.update("\x00");
    h.update(guide_ver);
    h.update(if (is_edit) "\x01" else "\x00");
    h.update(if (transparent) "\x01" else "\x00");
    h.update(prev_json);
    return h.final();
}

test "prompt_writer #61: quoted text preserved via retry/fallback, cache hit, and prompt skips writer" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"default_model":"qwen-image-2.1-turbo","models":[
        \\  {"id":"qwen-image-2.1-turbo","family":"Qwen-Image-2.1","prompt_format":"natural_text"},
        \\  {"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox"}
        \\]}}
    );
    defer caps.deinit(gpa);

    // Mock backend that drops the quoted text on attempt 1, then includes it verbatim on retry (attempt 2)!
    const RetryMock = struct {
        calls: u32 = 0,
        last_system: ?[]u8 = null,
        gpa: Allocator,

        fn deinit(self: *@This()) void {
            if (self.last_system) |s| self.gpa.free(s);
        }
        fn noopImg(_: *anyopaque, a: Allocator, _: bool, _: []const u8) dc.BackendError![]u8 {
            return a.dupe(u8, "{}");
        }
        fn noopScore(_: *anyopaque, a: Allocator, _: []const u8) dc.BackendError![]u8 {
            return a.dupe(u8, "{}");
        }
        fn noopPut(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const u8) dc.BackendError!void {
            // No-op mock artifact write.
        }
        fn noopGet(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8) dc.BackendError![]u8 {
            return error.NotFound;
        }
        fn noopList(_: *anyopaque, a: Allocator, _: []const u8) dc.BackendError![]u8 {
            return a.dupe(u8, "{}");
        }
        fn completeImpl(ctx: *anyopaque, a: Allocator, req: @import("protocol").CompleteRequest) dc.BackendError![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.last_system) |old| self.gpa.free(old);
            self.last_system = if (req.system) |s| try self.gpa.dupe(u8, s) else null;
            if (self.calls == 1) {
                return a.dupe(u8, "{\"prompt\":\"A warm neon cafe sign glowing in the rain.\",\"aspect\":\"16:9\"}");
            }
            return a.dupe(u8, "{\"prompt\":\"A warm neon cafe sign reading \\\"LA BOULANGERIE 1924\\\" glowing in the rain.\",\"aspect\":\"16:9\"}");
        }
        fn backend(self: *@This()) dc.Backend {
            return .{
                .ctx = self,
                .postImageFn = noopImg,
                .postVisionScoreFn = noopScore,
                .completeFn = completeImpl,
                .putArtifactFn = noopPut,
                .getArtifactFn = noopGet,
                .listArtifactsFn = noopList,
            };
        }
    };

    var mock: RetryMock = .{ .gpa = gpa };
    defer mock.deinit();
    var cache: PromptCache = .{};
    defer cache.deinit(gpa);

    // 1. Attempt 1 drops "LA BOULANGERIE 1924" -> automatic retry -> attempt 2 includes it verbatim!
    var w1 = try writePrompt(gpa, io, mock.backend(), &caps, null, &cache, .{
        .brief = "Rainy Parisian storefront with neon sign \"LA BOULANGERIE 1924\"",
        .model_id = "auto",
    });
    defer w1.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), mock.calls);
    try std.testing.expectEqualStrings("qwen-image-2.1.draw", w1.guide_id);
    try std.testing.expect(std.mem.find(u8, w1.prompt, "LA BOULANGERIE 1924") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_system.?, "Qwen-Image-2.1") != null);

    // 2. Identical (brief, model, guide) hits cache -> 0 new LLM call!
    var w2 = try writePrompt(gpa, io, mock.backend(), &caps, null, &cache, .{
        .brief = "Rainy Parisian storefront with neon sign \"LA BOULANGERIE 1924\"",
        .model_id = "auto",
    });
    defer w2.deinit(gpa);
    try std.testing.expect(w2.used_cache);
    try std.testing.expectEqual(@as(u32, 2), mock.calls);
    try std.testing.expectEqualStrings(w1.prompt, w2.prompt);

    // 3. Inside generate_image: passing `prompt` skips the writer (`complete_calls == 0`);
    // passing `brief` calls the writer and persists `brief` + `guide` in `iters/iter_NN.json`!
    const v1 = @import("tools_v1.zig");
    const art = @import("artifacts.zig");
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 110);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);
    const enc_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const png_b64 = try gpa.alloc(u8, enc_len);
    defer gpa.free(png_b64);
    _ = std.base64.standard.Encoder.encode(png_b64, png_bytes);

    var m_img: v1.MockBackend = .{
        .gpa = gpa,
        .png_b64 = png_b64,
        .complete_reply = "{\"prompt\":\"A sunlit studio photograph of a ceramic teapot with \\\"TEA TIME\\\" stamped on its side.\",\"aspect\":\"4:3\"}",
    };
    defer m_img.deinit();
    var tctx: v1.ToolContext = .{ .io = io, .session_id = "s-61", .taste_dir = "/tmp", .caps = &caps, .backend = m_img.backend() };
    defer tctx.deinit(gpa);

    var r_direct = try v1.execute(gpa, &tctx, "generate_image", "{\"prompt\":\"direct user prompt\"}");
    defer r_direct.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_direct.exit_code);
    try std.testing.expectEqual(@as(u32, 0), m_img.complete_calls);

    var r_brief = try v1.execute(gpa, &tctx, "generate_image", "{\"brief\":\"ceramic teapot saying \\\"TEA TIME\\\"\"}");
    defer r_brief.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_brief.exit_code);
    try std.testing.expectEqual(@as(u32, 1), m_img.complete_calls);

    const v2_raw = try m_img.backend().getArtifact(gpa, "s-61", "iters/iter_02.json");
    defer gpa.free(v2_raw);
    try std.testing.expect(std.mem.find(u8, v2_raw, "\"brief\":\"ceramic teapot") != null);
    try std.testing.expect(std.mem.find(u8, v2_raw, "\"id\":\"qwen-image-2.1.draw\"") != null);
    try std.testing.expect(std.mem.find(u8, v2_raw, "\"version\":\"1.0.0\"") != null);
}

test "prompt_writer #65: French guillemets, curly quotes & generic fallback announced in plan and image_version" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. `#65.2`: extractQuotedTexts handles straight `"..."`, French `« ... »` (with space/NBSP), `“...”` and `‘...’`.
    var quotes: std.ArrayList([]const u8) = .empty;
    defer quotes.deinit(gpa);
    const fr = "Une affiche avec «\xC2\xA0CAFÉ DE FLORE\xC2\xA0», “PARIS 1924”, ‘OUVERT’ et \"BISTRO\".";
    try extractQuotedTexts(gpa, fr, &quotes);
    try std.testing.expectEqual(@as(usize, 4), quotes.items.len);
    try std.testing.expectEqualStrings("CAFÉ DE FLORE", quotes.items[0]);
    try std.testing.expectEqualStrings("PARIS 1924", quotes.items[1]);
    try std.testing.expectEqualStrings("OUVERT", quotes.items[2]);
    try std.testing.expectEqualStrings("BISTRO", quotes.items[3]);

    // 2. `#65.1`: unknown model without a family guide records `guide:"generic"` in BOTH `plan.json` and `iters/iter_01.json`!
    var caps = try dc.parseCapabilities(gpa,
        \\{"image":{"enabled":true,"default_model":"mystery-flux-9","models":[
        \\  {"id":"mystery-flux-9","family":"Mystery-Flux","prompt_format":"natural_text"}
        \\]}}
    );
    defer caps.deinit(gpa);

    const v1 = @import("tools_v1.zig");
    const art = @import("artifacts.zig");
    const director = @import("tools_director.zig");
    const pix = try gpa.alloc(u8, 4 * 4 * 3);
    defer gpa.free(pix);
    @memset(pix, 90);
    const png_bytes = try art.png.encodePngRgb(gpa, .{ .width = 4, .height = 4, .pixels = pix });
    defer gpa.free(png_bytes);
    const enc_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const png_b64 = try gpa.alloc(u8, enc_len);
    defer gpa.free(png_b64);
    _ = std.base64.standard.Encoder.encode(png_b64, png_bytes);

    var mock: v1.MockBackend = .{
        .gpa = gpa,
        .png_b64 = png_b64,
        .complete_reply = "{\"prompt\":\"A poster reading \\\"CAFÉ DE FLORE\\\" in warm gold letters.\"}",
    };
    defer mock.deinit();
    var tctx: v1.ToolContext = .{ .io = io, .session_id = "s-65", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer tctx.deinit(gpa);

    var r_plan = try director.execute(gpa, &tctx, "set_plan", "{\"request\":\"poster\",\"checklist\":[{\"id\":\"c1\",\"text\":\"says « CAFÉ DE FLORE »\"}]}");
    defer r_plan.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, r_plan.output, "guide=generic") != null);
    const plan_raw = try mock.backend().getArtifact(gpa, "s-65", "plan.json");
    defer gpa.free(plan_raw);
    try std.testing.expect(std.mem.find(u8, plan_raw, "\"guide\":\"generic\"") != null);

    var r_gen = try v1.execute(gpa, &tctx, "generate_image", "{\"brief\":\"poster « CAFÉ DE FLORE »\"}");
    defer r_gen.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_gen.exit_code);
    try std.testing.expect(std.mem.find(u8, r_gen.output, "generic prompt guide") != null);
    const v1_raw = try mock.backend().getArtifact(gpa, "s-65", "iters/iter_01.json");
    defer gpa.free(v1_raw);
    try std.testing.expect(std.mem.find(u8, v1_raw, "\"guide\":\"generic\"") != null);
}
