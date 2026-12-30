//! OpenAI + `neutrino-serve` `/v1/chat/completions` JSON request encoder
//! (including multimodal image sliding windows and voice heard-boundary annotations).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("root.zig");
const tool_repair = @import("tool_repair.zig");

const Allocator = std.mem.Allocator;

/// Encodes `ChatRequest` as an OpenAI + neutrino JSON body.
pub fn encodeChatRequestBody(gpa: Allocator, out: *std.ArrayList(u8), req: llm.ChatRequest) Allocator.Error!void {
    try out.appendSlice(gpa, "{\"model\":");
    try protocol.appendJsonString(gpa, out, req.model);
    try out.appendSlice(gpa, ",\"stream\":true,\"stream_options\":{\"include_progress\":true}");
    if (req.temperature) |temp| {
        try out.print(gpa, ",\"temperature\":{d:.3}", .{temp});
    }
    if (req.top_p) |tp| {
        try out.print(gpa, ",\"top_p\":{d:.3}", .{tp});
    }
    if (req.top_k) |tk| {
        try out.print(gpa, ",\"top_k\":{d}", .{tk});
    }
    if (req.min_p) |mp| {
        try out.print(gpa, ",\"min_p\":{d:.3}", .{mp});
    }
    try out.print(gpa, ",\"max_tokens\":{d}", .{req.max_tokens});

    if (req.reasoning_effort) |re| {
        try out.appendSlice(gpa, ",\"reasoning_effort\":");
        try protocol.appendJsonString(gpa, out, re);
    }
    if (req.thinking_budget_tokens) |tb| {
        try out.print(gpa, ",\"thinking_budget_tokens\":{d}", .{tb});
    }
    if (req.loop_detection) |ld| {
        try out.appendSlice(gpa, if (ld) ",\"loop_detection\":true" else ",\"loop_detection\":false");
    }
    if (req.include_entropy) {
        try out.appendSlice(gpa, ",\"include_entropy\":true");
    }
    if (req.latent_steps) |ls| {
        if (ls > 0) try out.print(gpa, ",\"latent_steps\":{d}", .{ls});
    }
    if (req.latent_temp) |lt| {
        try out.print(gpa, ",\"latent_temp\":{d:.3}", .{lt});
    }
    if (req.session_id) |sid| {
        try out.print(gpa, ",\"session_id\":{d}", .{sid});
    }
    if (req.response_format_json) |rf| {
        if (rf.len > 0) {
            try out.appendSlice(gpa, ",\"response_format\":");
            try out.appendSlice(gpa, rf);
        }
    }
    if (req.cache_namespace) |ns| {
        try out.appendSlice(gpa, ",\"cache_namespace\":");
        try protocol.appendJsonString(gpa, out, ns);
    }
    if (req.cache_policy) |cp| {
        try out.appendSlice(gpa, ",\"cache_policy\":");
        try protocol.appendJsonString(gpa, out, cp);
    }
    if (req.no_disk_cache) {
        try out.appendSlice(gpa, ",\"no_disk_cache\":true");
    }
    if (req.kv_key_id) |kid| {
        if (!req.no_disk_cache and kid.len > 0) {
            try out.appendSlice(gpa, ",\"kv_key_id\":");
            try protocol.appendJsonString(gpa, out, kid);
            if (req.kv_key_strict) {
                try out.appendSlice(gpa, ",\"kv_key_strict\":true");
            }
        }
    }
    if (req.tool_mode) |tm| {
        try out.appendSlice(gpa, ",\"tool_mode\":");
        try protocol.appendJsonString(gpa, out, tm);
    }
    if (req.allowed_tools) |at| {
        try out.appendSlice(gpa, ",\"allowed_tools\":[");
        for (at, 0..) |name, i| {
            if (i > 0) try out.append(gpa, ',');
            try protocol.appendJsonString(gpa, out, name);
        }
        try out.append(gpa, ']');
    }

    if (req.tools.len > 0) {
        try out.appendSlice(gpa, ",\"tools\":[");
        for (req.tools, 0..) |t, i| {
            if (i > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, "{\"type\":\"function\",\"function\":{\"name\":");
            try protocol.appendJsonString(gpa, out, t.name);
            try out.appendSlice(gpa, ",\"description\":");
            try protocol.appendJsonString(gpa, out, t.description);
            try out.appendSlice(gpa, ",\"parameters\":");
            try out.appendSlice(gpa, t.parameters_json);
            try out.appendSlice(gpa, "}}");
        }
        try out.append(gpa, ']');
    }

    try out.appendSlice(gpa, ",\"messages\":[");
    var total_images: usize = 0;
    if (req.max_context_images != null) {
        for (req.nodes) |node| {
            if (node.kind == .user or node.kind == .tool or node.kind == .compact) total_images += node.images.len;
        }
    }
    const skip_images: usize = if (req.max_context_images) |cap|
        (if (total_images > cap) total_images - cap else 0)
    else
        0;
    var seen_images: usize = 0;

    var first_msg = true;
    for (req.nodes) |node| {
        if (node.kind == .meta or node.kind == .heard) continue;
        if (!first_msg) try out.append(gpa, ',');
        first_msg = false;
        switch (node.kind) {
            .meta, .heard => unreachable,
            .system => {
                try out.appendSlice(gpa, "{\"role\":\"system\",\"content\":");
                try protocol.appendJsonString(gpa, out, node.content orelse "");
                try out.append(gpa, '}');
            },
            .user => {
                try out.appendSlice(gpa, "{\"role\":\"user\",\"content\":");
                const merged_note = try formatUserForLlmAlloc(gpa, node.content, node.note, node.dictated);
                defer if (merged_note) |mn| gpa.free(mn);
                const eff_content: ?[]const u8 = if (merged_note) |mn| mn else node.content;
                try appendMultimodalContent(gpa, out, eff_content, node.images, skip_images, &seen_images);
                try out.append(gpa, '}');
            },
            .compact => {
                try out.appendSlice(gpa, "{\"role\":\"user\",\"content\":");
                try appendMultimodalContent(gpa, out, node.content, node.images, skip_images, &seen_images);
                try out.append(gpa, '}');
            },
            .assistant => {
                try out.appendSlice(gpa, "{\"role\":\"assistant\",\"content\":");
                if (node.content) |c| {
                    if (node.heard_bytes) |hb| {
                        const cut = protocol.clampUtf8Boundary(c, hb);
                        if (cut < c.len) {
                            const heard = c[0..cut];
                            const unheard = c[cut..];
                            const annotated = if (heard.len > 0)
                                try gpa.print(
                                    "{s}\n\n[interrupted: the user stopped you here and did NOT hear the rest of your reply: \"{s}\"]",
                                    .{ heard, unheard },
                                )
                            else
                                try gpa.print(
                                    "[interrupted: the user stopped you before hearing any of your reply: \"{s}\"]",
                                    .{unheard},
                                );
                            defer gpa.free(annotated);
                            try protocol.appendJsonString(gpa, out, annotated);
                        } else {
                            try protocol.appendJsonString(gpa, out, c);
                        }
                    } else {
                        try protocol.appendJsonString(gpa, out, c);
                    }
                } else {
                    try out.appendSlice(gpa, "null");
                }
                if (node.tool_calls.len > 0) {
                    try out.appendSlice(gpa, ",\"tool_calls\":[");
                    for (node.tool_calls, 0..) |tc, ci| {
                        if (ci > 0) try out.append(gpa, ',');
                        const name_ok = if (req.tools.len > 0)
                            tool_repair.findSchema(req.tools, tc.name) != null or protocol.isReservedOrchestrationTool(tc.name)
                        else
                            tool_repair.isSimpleToolIdent(tc.name);
                        const safe_name: []const u8 = if (name_ok) tc.name else tool_repair.invalid_tool_placeholder;
                        const safe_args: []const u8 = if (name_ok and tool_repair.isValidJsonObject(gpa, tc.arguments))
                            tc.arguments
                        else
                            "{}";
                        try out.appendSlice(gpa, "{\"id\":");
                        try protocol.appendJsonString(gpa, out, tc.id);
                        try out.appendSlice(gpa, ",\"type\":\"function\",\"function\":{\"name\":");
                        try protocol.appendJsonString(gpa, out, safe_name);
                        try out.appendSlice(gpa, ",\"arguments\":");
                        try protocol.appendJsonString(gpa, out, safe_args);
                        try out.appendSlice(gpa, "}}");
                    }
                    try out.append(gpa, ']');
                }
                try out.append(gpa, '}');
            },
            .tool => {
                try out.appendSlice(gpa, "{\"role\":\"tool\",\"tool_call_id\":");
                try protocol.appendJsonString(gpa, out, node.call_id orelse "");
                try out.appendSlice(gpa, ",\"content\":");
                try appendMultimodalContent(gpa, out, node.content, node.images, skip_images, &seen_images);
                try out.append(gpa, '}');
            },
        }
    }
    try out.appendSlice(gpa, "]}");
}

fn formatUserForLlmAlloc(
    gpa: Allocator,
    content_opt: ?[]const u8,
    note_opt: ?[]const u8,
    dictated_opt: ?[]const protocol.DictatedSpan,
) Allocator.Error!?[]u8 {
    const note = std.mem.trim(u8, note_opt orelse "", " \t\r\n");
    const content = content_opt orelse "";
    const has_dictated = if (dictated_opt) |ds|
        ds.len > 0 and content.len > 0 and protocol.dictated.validateSpans(content, ds) == null
    else
        false;

    if (!has_dictated) {
        return formatUserWithNoteAlloc(gpa, content_opt, note_opt);
    }

    const spans = dictated_opt.?;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, content);
    try out.appendSlice(gpa, "\n\n[SPEECH-TO-TEXT NOTICE:\n");
    if (protocol.dictated.isAllDictated(content, spans)) {
        try out.appendSlice(
            gpa,
            "This entire message was dictated via speech recognition.\n" ++
                "Understand the likely meaning (a word may stand for another that sounds alike, " ++
                "especially names, commands, paths, numbers, and technical terms), use the thread context " ++
                "to settle it, do not comment on obvious recognition mistakes, and ask only if the doubt " ++
                "would change what you do. Before any irreversible action that rests on a doubtful word, " ++
                "check it with the user first.\n]",
        );
    } else {
        try out.appendSlice(
            gpa,
            "Only these passages were dictated via speech recognition (everything else in the message was typed and is exact):\n",
        );
        for (spans) |sp| {
            try out.appendSlice(gpa, "- ");
            try protocol.appendJsonString(gpa, &out, content[sp.start..sp.end]);
            try out.append(gpa, '\n');
        }
        try out.appendSlice(
            gpa,
            "Understand the likely meaning of the dictated passages (a word may stand for another that sounds alike, " ++
                "especially names, commands, paths, numbers, and technical terms), use the typed text and the thread context " ++
                "to settle it, do not comment on obvious recognition mistakes, and ask only if the doubt would change what you do. " ++
                "Before any irreversible action that rests on a doubtful word, check it with the user first.\n]",
        );
    }
    if (note.len > 0) {
        try out.print(gpa, "\n\n[NOTE FOR MODEL (not written by the user):\n{s}\n]", .{note});
    }
    return try out.toOwnedSlice(gpa);
}

fn formatUserWithNoteAlloc(
    gpa: Allocator,
    content_opt: ?[]const u8,
    note_opt: ?[]const u8,
) Allocator.Error!?[]u8 {
    const note = std.mem.trim(u8, note_opt orelse "", " \t\r\n");
    if (note.len == 0) return null;
    const content = content_opt orelse "";
    if (content.len == 0) {
        return try gpa.print("[NOTE FOR MODEL (not written by the user):\n{s}\n]", .{note});
    }
    return try gpa.print("{s}\n\n[NOTE FOR MODEL (not written by the user):\n{s}\n]", .{ content, note });
}

fn appendMultimodalContent(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    content_opt: ?[]const u8,
    images: []const []const u8,
    skip_images: usize,
    seen_images: *usize,
) Allocator.Error!void {
    if (images.len == 0) {
        try protocol.appendJsonString(gpa, out, content_opt orelse "");
        return;
    }
    const base_idx = seen_images.*;
    seen_images.* += images.len;

    var kept_count: usize = 0;
    for (0..images.len) |i| {
        if (base_idx + i >= skip_images) kept_count += 1;
    }
    if (kept_count == 0) {
        const txt = content_opt orelse "";
        if (txt.len > 0) {
            const combined = try gpa.print("{s}\n[previous image omitted]", .{txt});
            defer gpa.free(combined);
            try protocol.appendJsonString(gpa, out, combined);
        } else {
            try protocol.appendJsonString(gpa, out, "[previous image omitted]");
        }
        return;
    }

    try out.append(gpa, '[');
    var emitted: usize = 0;
    for (images, 0..) |uri, i| {
        if (base_idx + i < skip_images) continue;
        if (emitted > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"type\":\"image_url\",\"image_url\":{\"url\":");
        try protocol.appendJsonString(gpa, out, uri);
        try out.appendSlice(gpa, "}}");
        emitted += 1;
    }
    if (content_opt) |txt| {
        if (txt.len > 0) {
            try out.appendSlice(gpa, ",{\"type\":\"text\",\"text\":");
            try protocol.appendJsonString(gpa, out, txt);
            try out.append(gpa, '}');
        }
    }
    try out.append(gpa, ']');
}

// ---- Unit tests ------------------------------------------------------------

test "encodeChatRequestBody produces valid JSON with neutrino extensions" {
    const gpa = std.testing.allocator;
    const nodes = [_]protocol.SessionNode{
        .{ .id = "n0", .kind = .meta, .cwd = "/tmp" },
        .{ .id = "n1", .parent = "n0", .kind = .system, .content = "You are tau." },
        .{ .id = "n2", .parent = "n1", .kind = .user, .content = "Hi" },
    };
    const allowed = [_][]const u8{"read"};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try encodeChatRequestBody(gpa, &out, .{
        .model = "qwen4-35b-a3b",
        .nodes = &nodes,
        .tool_mode = "required",
        .allowed_tools = &allowed,
        .cache_namespace = "tau-s1",
        .latent_steps = 4,
        .latent_temp = 0.7,
        .session_id = 42,
        .response_format_json = "{\"type\":\"json_object\"}",
    });

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.items, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("required", obj.get("tool_mode").?.string);
    try std.testing.expectEqualStrings("tau-s1", obj.get("cache_namespace").?.string);
    try std.testing.expectEqual(@as(i64, 4), obj.get("latent_steps").?.integer);
    try std.testing.expectEqual(@as(i64, 42), obj.get("session_id").?.integer);
    try std.testing.expectEqualStrings("json_object", obj.get("response_format").?.object.get("type").?.string);
    try std.testing.expectEqual(@as(usize, 2), obj.get("messages").?.array.items.len);
}

test "encodeChatRequestBody serializes neutrino #160 kv_key_id and no_disk_cache fields" {
    const gpa = std.testing.allocator;
    const nodes = [_]protocol.SessionNode{
        .{ .id = "n1", .kind = .system, .content = "You are tau." },
        .{ .id = "n2", .kind = .user, .content = "Secret" },
    };
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try encodeChatRequestBody(gpa, &out, .{
            .model = "qwen4-35b-a3b",
            .nodes = &nodes,
            .kv_key_id = "vault:0123456789abcdef",
            .kv_key_strict = true,
        });
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.items, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expect(obj.get("no_disk_cache") == null);
        try std.testing.expectEqualStrings("vault:0123456789abcdef", obj.get("kv_key_id").?.string);
        try std.testing.expectEqual(true, obj.get("kv_key_strict").?.bool);
    }
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try encodeChatRequestBody(gpa, &out, .{
            .model = "qwen4-35b-a3b",
            .nodes = &nodes,
            .no_disk_cache = true,
            .kv_key_id = "vault:0123456789abcdef",
        });
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.items, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqual(true, obj.get("no_disk_cache").?.bool);
        try std.testing.expect(obj.get("kv_key_id") == null);
    }
}

test "encodeChatRequestBody renders heard-boundary interruption on UTF-8 boundaries" {
    const gpa = std.testing.allocator;
    // "Bonjour à tous" -> "Bonjour " (8B) + "à" (2B: 0xC3 0xA0) + " tous"
    const text = "Bonjour \xc3\xa0 tous, voici la suite";
    const nodes = [_]protocol.SessionNode{
        .{ .id = "n1", .kind = .system, .content = "Voice persona" },
        .{ .id = "n2", .kind = .assistant, .content = text, .heard_bytes = 9 }, // mid-char inside 'à' -> clamps to 8
        .{ .id = "n3", .kind = .assistant, .content = "Complete reply", .heard_bytes = 100 },
        .{ .id = "n4", .kind = .assistant, .content = "Not heard", .heard_bytes = 0 },
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try encodeChatRequestBody(gpa, &out, .{ .model = "qwen4-35b-a3b", .nodes = &nodes });

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.items, .{});
    defer parsed.deinit();
    const msgs = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), msgs.len);
    const m1 = msgs[1].object.get("content").?.string;
    try std.testing.expect(std.mem.startsWith(u8, m1, "Bonjour \n\n[interrupted:"));
    try std.testing.expect(std.mem.find(u8, m1, "\xc3\xa0 tous, voici la suite") != null);
    try std.testing.expectEqualStrings("Complete reply", msgs[2].object.get("content").?.string);
    const m3 = msgs[3].object.get("content").?.string;
    try std.testing.expect(std.mem.find(u8, m3, "before hearing any") != null);
}

test "encodeChatRequestBody omits temperature by default and serializes explicit overrides (#33)" {
    const gpa = std.testing.allocator;
    const nodes = [_]protocol.SessionNode{
        .{ .id = "n1", .kind = .user, .content = "Hello" },
    };
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try encodeChatRequestBody(gpa, &out, .{ .model = "qwen4-35b-a3b", .nodes = &nodes });
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.items, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("temperature") == null);
    }
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try encodeChatRequestBody(gpa, &out, .{
            .model = "qwen4-35b-a3b",
            .nodes = &nodes,
            .temperature = 0.0,
        });
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.items, .{});
        defer parsed.deinit();
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), parsed.value.object.get("temperature").?.float, 0.001);
    }
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try encodeChatRequestBody(gpa, &out, .{
            .model = "qwen4-35b-a3b",
            .nodes = &nodes,
            .temperature = 0.2,
        });
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.items, .{});
        defer parsed.deinit();
        try std.testing.expectApproxEqAbs(@as(f64, 0.2), parsed.value.object.get("temperature").?.float, 0.001);
    }
}

test "#129: encodeChatRequestBody sanitizes unreadable tool arguments and unknown tool names" {
    const gpa = std.testing.allocator;
    const tools = [_]llm.ToolSchema{
        .{
            .name = "bash",
            .description = "shell",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"cmd\":{\"type\":\"string\"}},\"required\":[\"cmd\"]}",
        },
    };
    const bad_calls = [_]protocol.ToolCall{
        .{ .id = "c1", .name = "bash", .arguments = "true\"}" },
        .{ .id = "c2", .name = "bash", .arguments = "{\"cmd\": \"rm -rf /tm" },
        .{ .id = "c3", .name = "oD2wK9wQpP:bogus", .arguments = "{\"cmd\": \"ls\"}" },
        .{ .id = "c4", .name = "bash", .arguments = "{\"cmd\": \"pwd\"}" },
    };
    const nodes = [_]protocol.SessionNode{
        .{ .id = "n1", .kind = .system, .content = "You are tau." },
        .{ .id = "n2", .kind = .user, .content = "Check" },
        .{ .id = "n3", .kind = .assistant, .tool_calls = &bad_calls },
    };

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try encodeChatRequestBody(gpa, &out, .{
        .model = "mistral-v15",
        .nodes = &nodes,
        .tools = &tools,
    });

    try std.testing.expect(std.mem.find(u8, out.items, "true\\\"}") == null);
    try std.testing.expect(std.mem.find(u8, out.items, "rm -rf /tm") == null);
    try std.testing.expect(std.mem.find(u8, out.items, "oD2wK9wQpP:bogus") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.items, .{});
    defer parsed.deinit();
    const msgs = parsed.value.object.get("messages").?.array.items;
    const tcs = msgs[2].object.get("tool_calls").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), tcs.len);

    try std.testing.expectEqualStrings("bash", tcs[0].object.get("function").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("{}", tcs[0].object.get("function").?.object.get("arguments").?.string);

    try std.testing.expectEqualStrings("bash", tcs[1].object.get("function").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("{}", tcs[1].object.get("function").?.object.get("arguments").?.string);

    try std.testing.expectEqualStrings(tool_repair.invalid_tool_placeholder, tcs[2].object.get("function").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("{}", tcs[2].object.get("function").?.object.get("arguments").?.string);

    try std.testing.expectEqualStrings("bash", tcs[3].object.get("function").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("{\"cmd\": \"pwd\"}", tcs[3].object.get("function").?.object.get("arguments").?.string);
}
