//! QA robustness & neutrino wire-contract tests for `llm` (`#9`):
//! SSE parser fuzzing, exhaustive `OutOfMemory` failure injection, and
//! `tau <-> neutrino-serve` OpenAI/SSE/`allowed_tools`/`tool_mode` contracts.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("root.zig");
const sse = @import("sse.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

fn fuzzSseFeedLine(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [2048]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var acc = sse.StreamAccumulator.init(testing.allocator);
    defer acc.deinit();

    var it = std.mem.splitScalar(u8, input, '\n');
    while (it.next()) |line| {
        _ = acc.feedLine(line, null) catch return;
    }
    var res = acc.finish() catch return;
    defer res.deinit(testing.allocator);
}

test "fuzz SSE StreamAccumulator never crashes or leaks" {
    try testing.fuzz({}, fuzzSseFeedLine, .{
        .corpus = &.{
            "",
            "data: [DONE]\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"hi\",\"reasoning_content\":\"hmm\"}}]}\ndata: [DONE]\n",
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}\n",
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":99999999,\"id\":\"bad\"}]}}]}\n",
            "data: {not valid json\n: keepalive comment\nevent: ping\n",
        },
    });
}

fn checkSseStreamOom(gpa: Allocator) Allocator.Error!void {
    var acc = sse.StreamAccumulator.init(gpa);
    defer acc.deinit();

    const lines = [_][]const u8{
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"plan \"}}]}",
        "data: {\"choices\":[{\"delta\":{\"content\":\"hello \"}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5},\"timings\":{\"cached_tokens\":4}}",
        "data: [DONE]",
    };
    for (lines) |l| {
        _ = try acc.feedLine(l, null);
    }
    var res = try acc.finish();
    defer res.deinit(gpa);
}

test "SSE StreamAccumulator handles every OOM without leaking" {
    try testing.checkAllAllocationFailures(testing.allocator, checkSseStreamOom, .{});
}

test "contract: encodeChatRequestBody matches neutrino-serve OpenAI + tool_mask + cache wire fields" {
    const gpa = testing.allocator;
    const nodes = [_]protocol.SessionNode{
        .{ .id = "n0", .kind = .system, .content = "Immutable system prompt." },
        .{ .id = "n1", .kind = .user, .content = "Inspect build.zig" },
    };
    const tools = [_]llm.ToolSchema{
        .{
            .name = "read",
            .description = "Read a file",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}",
        },
    };
    const allowed = [_][]const u8{"read"};

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try llm.encodeChatRequestBody(gpa, &body, .{
        .model = "qwen4-35b-a3b",
        .nodes = &nodes,
        .tools = &tools,
        .tool_mode = "required",
        .allowed_tools = &allowed,
        .reasoning_effort = "low",
        .cache_namespace = "tau-sess-42",
        .cache_policy = "pin",
        .temperature = 0.2,
        .max_tokens = 512,
    });

    // Verify exact JSON schema expected by `neutrino/src/serve/openai.zig:ChatRequest`.
    const NeutrinoChatRequestContract = struct {
        model: []const u8,
        stream: bool,
        max_tokens: u32,
        reasoning_effort: []const u8,
        cache_namespace: []const u8,
        cache_policy: []const u8,
        tool_mode: []const u8,
        allowed_tools: []const []const u8,
        messages: []const struct {
            role: []const u8,
            content: []const u8,
        },
        tools: []const struct {
            type: []const u8,
            function: struct {
                name: []const u8,
                description: []const u8,
            },
        },
    };
    const parsed = try std.json.parseFromSlice(NeutrinoChatRequestContract, gpa, body.items, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    const v = parsed.value;
    try testing.expectEqualStrings("qwen4-35b-a3b", v.model);
    try testing.expect(v.stream);
    try testing.expectEqual(@as(u32, 512), v.max_tokens);
    try testing.expectEqualStrings("low", v.reasoning_effort);
    try testing.expectEqualStrings("tau-sess-42", v.cache_namespace);
    try testing.expectEqualStrings("pin", v.cache_policy);
    try testing.expectEqualStrings("required", v.tool_mode);
    try testing.expectEqual(@as(usize, 1), v.allowed_tools.len);
    try testing.expectEqualStrings("read", v.allowed_tools[0]);
    try testing.expectEqual(@as(usize, 2), v.messages.len);
    try testing.expectEqualStrings("system", v.messages[0].role);
    try testing.expectEqualStrings("user", v.messages[1].role);
    try testing.expectEqual(@as(usize, 1), v.tools.len);
    try testing.expectEqualStrings("function", v.tools[0].type);
    try testing.expectEqualStrings("read", v.tools[0].function.name);
}

test "contract: StreamAccumulator decodes exact neutrino-serve SSE frame formats" {
    const gpa = testing.allocator;
    var acc = sse.StreamAccumulator.init(gpa);
    defer acc.deinit();

    // Mirrors `neutrino/src/serve/openai.zig:formatChatSseChunkForModel` +
    // `formatChatToolCallSseChunkForModel` + final usage/timings frame.
    const neutrino_frames = [_][]const u8{
        "data: {\"id\":\"chatcmpl-7\",\"object\":\"chat.completion.chunk\",\"created\":1700000000,\"model\":\"qwen4-35b-a3b\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"checking\"},\"finish_reason\":null}]}",
        "data: {\"id\":\"chatcmpl-7\",\"object\":\"chat.completion.chunk\",\"created\":1700000000,\"model\":\"qwen4-35b-a3b\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Reading.\"},\"finish_reason\":null}]}",
        "data: {\"id\":\"chatcmpl-7\",\"object\":\"chat.completion.chunk\",\"created\":1700000000,\"model\":\"qwen4-35b-a3b\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_0\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"build.zig\\\"}\"}}]},\"finish_reason\":null}]}",
        "data: {\"id\":\"chatcmpl-7\",\"object\":\"chat.completion.chunk\",\"created\":1700000000,\"model\":\"qwen4-35b-a3b\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":64,\"completion_tokens\":12,\"total_tokens\":76},\"timings\":{\"cached_tokens\":48}}",
        "data: [DONE]",
    };

    var done = false;
    for (neutrino_frames) |line| {
        if (try acc.feedLine(line, null)) done = true;
    }
    try testing.expect(done);

    var res = try acc.finish();
    defer res.deinit(gpa);
    try testing.expectEqualStrings("checking", res.reasoning);
    try testing.expectEqualStrings("Reading.", res.content);
    try testing.expectEqual(@as(usize, 1), res.tool_calls.len);
    try testing.expectEqualStrings("call_0", res.tool_calls[0].id);
    try testing.expectEqualStrings("read", res.tool_calls[0].name);
    try testing.expectEqualStrings("{\"path\":\"build.zig\"}", res.tool_calls[0].arguments);
    try testing.expectEqual(@as(u32, 64), res.prompt_tokens);
    try testing.expectEqual(@as(u32, 12), res.completion_tokens);
    try testing.expectEqual(@as(u32, 48), res.cached_tokens);
}

test "encodeChatRequestBody serializes multimodal tool results, max_context_images, thinking_budget_tokens & include_entropy" {
    const gpa = testing.allocator;
    const img1 = [_][]const u8{"data:image/png;base64,OLD1"};
    const img2 = [_][]const u8{"data:image/png;base64,NEW2"};
    const nodes = [_]protocol.SessionNode{
        .{ .id = "n1", .kind = .system, .content = "Sys" },
        .{ .id = "n2", .kind = .tool, .call_id = "c1", .tool_name = "gen", .content = "old", .images = &img1 },
        .{ .id = "n3", .kind = .user, .content = "now", .images = &img2 },
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try llm.encodeChatRequestBody(gpa, &out, .{
        .model = "qwen4-35b-a3b",
        .nodes = &nodes,
        .reasoning_effort = "low",
        .thinking_budget_tokens = 256,
        .include_entropy = true,
        .max_context_images = 1,
    });
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.items, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, 256), parsed.value.object.get("thinking_budget_tokens").?.integer);
    try testing.expect(parsed.value.object.get("include_entropy").?.bool);
    const msgs = parsed.value.object.get("messages").?.array.items;
    try testing.expect(std.mem.find(u8, msgs[1].object.get("content").?.string, "[previous image omitted]") != null);
    try testing.expectEqualStrings("data:image/png;base64,NEW2", msgs[2].object.get("content").?.array.items[0].object.get("image_url").?.object.get("url").?.string);
}
