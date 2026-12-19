//! Deterministic unit tests for `#23`: multi-agent `eval` orchestration (`agent/*`,
//! `agent/pmap` + `:schema`, CoW fork/merge, cascade `X-Request-Id` cancel, `sys/status`)
//! and multimodal macro-batch (`img/generate`, `img/edit`, `img/score` batch, `vram/workflow`).

const std = @import("std");
const llm = @import("llm");
const core = @import("root.zig");
const eval_bridge = @import("eval_bridge.zig");

const test_caps_json =
    \\{
    \\  "llm": {
    \\    "model": "qwen4-35b-a3b",
    \\    "max_ctx": 262144,
    \\    "max_slots": 4,
    \\    "vision": true,
    \\    "elastic_vram": true,
    \\    "vram_ceiling_mib": 22000,
    \\    "cancel_by_request_id": true,
    \\    "judge": true,
    \\    "latent_steps": true,
    \\    "json_schema": true
    \\  },
    \\  "vision": { "vqa_score": true, "vqa_score_batch": true },
    \\  "image": { "enabled": true }
    \\}
;

// Minimal valid 1x1 PNG encoded as base64.
const tiny_png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";

fn makeTmpSession(gpa: std.mem.Allocator, io: std.Io, tmp_dir_path: []const u8) !struct { engine: core.Engine, sid: []u8 } {
    var engine = try core.Engine.init(gpa, io, tmp_dir_path, null);
    errdefer engine.deinit();
    const sid = try engine.store.createSession(tmp_dir_path, "qwen4-35b-a3b", "You are tau.");
    return .{ .engine = engine, .sid = sid };
}

test "eval #23: sys/status, agent/group, board, fork CoW, await with entropy & group-close" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_path);

    var env = try makeTmpSession(gpa, io, tmp_path);
    defer {
        gpa.free(env.sid);
        env.engine.deinit();
    }

    var mock: llm.MockClient = .{
        .replies = &.{
            .{ .content = "Verified module A cleanly.", .first_step_entropy = 0.25, .mean_entropy = 0.31 },
        },
        .capabilities_json = test_caps_json,
        .io = io,
    };
    var cfg = try env.engine.tools_reg.loadConfig(gpa, tmp_path);
    defer cfg.deinit();
    var mcp_bridge: core.mcp_bridge_mod.McpBridge = .{};
    const vfs = try env.engine.workspaces.getOrCreate(env.sid);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const ctx: eval_bridge.EvalContext = .{
        .engine = &env.engine,
        .gpa = gpa,
        .cfg = &cfg,
        .mcp_bridge = &mcp_bridge,
        .vfs = vfs,
        .session_id = env.sid,
        .session_cwd = tmp_path,
        .client = mock.client(),
        .cancel_flag = &cancel_flag,
    };

    var res = try eval_bridge.execEval(ctx,
        \\{"code": "(do (def base-val 42) (let [st (sys/status) g (agent/group \"rev\") _ (agent/post \"rev\" \"start\") f (agent/fork {:task \"Inspect A\" :group \"rev\" :thinking :low :latent-steps 2 :include-entropy true}) r (agent/await (:id f) {:timeout-ms 5000}) board (agent/read-board \"rev\") cl (agent/group-close \"rev\")] {:slots (:max_slots st) :ok (:ok r) :res (:result r) :has_ent (not (nil? (:entropy r))) :evicted (:evicted_cache cl) :board_len (count board)}))"}
    );
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(std.mem.find(u8, res.output, ":slots 4") != null);
    try std.testing.expect(std.mem.find(u8, res.output, ":ok true") != null);
    try std.testing.expect(std.mem.find(u8, res.output, "Verified module A cleanly.") != null);
    try std.testing.expect(std.mem.find(u8, res.output, ":has_ent true") != null);
    try std.testing.expect(std.mem.find(u8, res.output, ":evicted true") != null);
    try std.testing.expectEqual(@as(u32, 1), mock.latent_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock.evictions_seen.load(.acquire));
}

test "eval #23: agent/pmap with closure mapper, structured JSON schema & kv-fork/merge" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_path);

    var env = try makeTmpSession(gpa, io, tmp_path);
    defer {
        gpa.free(env.sid);
        env.engine.deinit();
    }

    var mock: llm.MockClient = .{
        .replies = &.{
            .{ .content = "{\"file\":\"a.zig\",\"ok\":true}" },
            .{ .content = "{\"file\":\"b.zig\",\"ok\":true}" },
        },
        .capabilities_json = test_caps_json,
        .io = io,
    };
    var cfg = try env.engine.tools_reg.loadConfig(gpa, tmp_path);
    defer cfg.deinit();
    var mcp_bridge: core.mcp_bridge_mod.McpBridge = .{};
    const vfs = try env.engine.workspaces.getOrCreate(env.sid);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const ctx: eval_bridge.EvalContext = .{
        .engine = &env.engine,
        .gpa = gpa,
        .cfg = &cfg,
        .mcp_bridge = &mcp_bridge,
        .vfs = vfs,
        .session_id = env.sid,
        .session_cwd = tmp_path,
        .client = mock.client(),
        .cancel_flag = &cancel_flag,
    };

    var res = try eval_bridge.execEval(ctx,
        \\{"code": "(let [out (agent/pmap [\"a.zig\" \"b.zig\"] (fn [f] {:task (str \"Audit \" f) :schema {:file :string :ok :bool}}) {:concurrency 2}) fk (agent/kv-fork 7) mg (agent/kv-merge [(:session_id fk) 702] \"\\n\")] {:n (count out) :valid (every? :schema_valid out) :fk (:session_id fk) :mg (:session_id mg)})"}
    );
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(std.mem.find(u8, res.output, ":n 2") != null);
    try std.testing.expect(std.mem.find(u8, res.output, ":valid true") != null);
    try std.testing.expect(std.mem.find(u8, res.output, ":fk 701") != null);
    try std.testing.expectEqual(@as(u32, 2), mock.structured_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), mock.ephemeral_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock.fork_calls_seen.load(.acquire));
}

test "eval #23: agent/cancel sends targeted X-Request-Id cancel" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_path);

    var env = try makeTmpSession(gpa, io, tmp_path);
    defer {
        gpa.free(env.sid);
        env.engine.deinit();
    }

    var mock: llm.MockClient = .{
        .replies = &.{
            .{ .content = "Slow answer", .delay_ms = 2000 },
        },
        .capabilities_json = test_caps_json,
        .io = io,
    };
    var cfg = try env.engine.tools_reg.loadConfig(gpa, tmp_path);
    defer cfg.deinit();
    var mcp_bridge: core.mcp_bridge_mod.McpBridge = .{};
    const vfs = try env.engine.workspaces.getOrCreate(env.sid);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const ctx: eval_bridge.EvalContext = .{
        .engine = &env.engine,
        .gpa = gpa,
        .cfg = &cfg,
        .mcp_bridge = &mcp_bridge,
        .vfs = vfs,
        .session_id = env.sid,
        .session_cwd = tmp_path,
        .client = mock.client(),
        .cancel_flag = &cancel_flag,
    };

    var res = try eval_bridge.execEval(ctx,
        \\{"code": "(let [a (agent/spawn {:task \"Slow scan\"}) c (agent/cancel (:id a))] c)"}
    );
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(std.mem.find(u8, res.output, ":ok true") != null);
    try std.testing.expect(mock.cancel_requests_seen.load(.acquire) >= 1);
}

test "eval #23: multimodal macro-batch img/generate, batch img/score (#144) & vram/workflow" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_path);

    var env = try makeTmpSession(gpa, io, tmp_path);
    defer {
        gpa.free(env.sid);
        env.engine.deinit();
    }

    const gen_resp = "{\"data\":[{\"b64_json\":\"" ++ tiny_png_b64 ++ "\"},{\"b64_json\":\"" ++ tiny_png_b64 ++ "\"}]}";
    const batch_score_resp =
        \\{"model":"qwen4-35b-a3b","results":[{"scores":[{"clause":"red cube","p_yes":0.92}],"mean_score":0.92},{"scores":[{"clause":"red cube","p_yes":0.41}],"mean_score":0.41}],"elapsed_ms":12.5}
    ;

    var mock: llm.MockClient = .{
        .replies = &.{},
        .image_response_json = gen_resp,
        .vision_score_json = batch_score_resp,
        .io = io,
    };
    var cfg = try env.engine.tools_reg.loadConfig(gpa, tmp_path);
    defer cfg.deinit();
    var mcp_bridge: core.mcp_bridge_mod.McpBridge = .{};
    const vfs = try env.engine.workspaces.getOrCreate(env.sid);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const ctx: eval_bridge.EvalContext = .{
        .engine = &env.engine,
        .gpa = gpa,
        .cfg = &cfg,
        .mcp_bridge = &mcp_bridge,
        .vfs = vfs,
        .session_id = env.sid,
        .session_cwd = tmp_path,
        .client = mock.client(),
        .cancel_flag = &cancel_flag,
    };

    var res = try eval_bridge.execEval(ctx,
        \\{"code": "(let [wf (vram/workflow {:preset \"image\"}) imgs (img/generate {:prompt \"red cube\" :seeds [101 202]}) sc (img/score imgs [\"red cube\"]) _ (img/view (first imgs))] {:wf (:ok wf) :n (count imgs) :scores (count (:results sc))})"}
    );
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(std.mem.find(u8, res.output, ":wf true") != null);
    try std.testing.expect(std.mem.find(u8, res.output, ":n 2") != null);
    try std.testing.expect(std.mem.find(u8, res.output, ":scores 2") != null);
    try std.testing.expectEqual(@as(usize, 1), res.images.len);
    // Macro-batch guarantee: 2 seeds in 1 HTTP call, 2 images scored in 1 batch HTTP call.
    try std.testing.expectEqual(@as(u32, 1), mock.image_calls_seen.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock.vision_score_calls_seen.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), mock.workflow_calls_seen.load(.acquire));
}
