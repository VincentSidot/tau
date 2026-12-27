//! End-to-end deterministic tests for `/void/` mount (`#20`) and `eval` + `ValueStore`
//! + `ToolGate` + `:dry-run` + `ImageRef` / `(img/view ...)` + auto-spill (`#22`).

const std = @import("std");
const llm = @import("llm");
const tools = @import("tools");
const core = @import("root.zig");
const eval_bridge = core.eval_bridge_mod;

test "VoidFS /void/ mount works transparently through core read/edit tools without touching disk (#20)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_path);

    var engine = try core.Engine.init(gpa, io, tmp_path, null);
    defer engine.deinit();

    var mock: llm.MockClient = .{ .replies = &.{} };
    var cfg = try engine.tools_reg.loadConfig(gpa, tmp_path);
    defer cfg.deinit();

    var w = try engine.executeToolGuarded(
        gpa,
        &cfg,
        "s-void",
        tmp_path,
        "edit",
        "{\"path\":\"/void/self/scratch/calc.clj\",\"old_text\":\"\",\"new_text\":\"(+ 20 22)\"}",
        mock.client(),
    );
    defer w.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), w.exit_code);
    try std.testing.expect(std.mem.find(u8, w.output, "rev=1") != null);

    var r = try engine.executeToolGuarded(
        gpa,
        &cfg,
        "s-void",
        tmp_path,
        "read",
        "{\"path\":\"/void/self/scratch/calc.clj\"}",
        mock.client(),
    );
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r.exit_code);
    try std.testing.expectEqualStrings("(+ 20 22)", r.output);

    var man = try engine.executeToolGuarded(
        gpa,
        &cfg,
        "s-void",
        tmp_path,
        "read",
        "{\"path\":\"/void/manual/lisp\"}",
        mock.client(),
    );
    defer man.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), man.exit_code);
    try std.testing.expect(std.mem.find(u8, man.output, "Clojure-EDN") != null);
}

test "eval persists def/defn!, detects file staleness, enforces allowed_tools & dry-run, handles img/view and auto-spill (#22)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "version-one\n" });

    var png: [32]u8 = @splat(0);
    @memcpy(png[0..8], &[_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A });
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], 128, .big);
    std.mem.writeInt(u32, png[20..24], 64, .big);
    try tmp.dir.writeFile(io, .{ .sub_path = "shot.png", .data = &png });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_path);

    var engine = try core.Engine.init(gpa, io, tmp_path, null);
    defer engine.deinit();

    var mock: llm.MockClient = .{ .replies = &.{} };
    var cfg = try engine.tools_reg.loadConfig(gpa, tmp_path);
    defer cfg.deinit();
    var empty_mcp: core.mcp_bridge_mod.McpBridge = .{};
    defer empty_mcp.deinit(gpa);
    var cancel = std.atomic.Value(bool).init(false);
    const vfs = try engine.workspaces.getOrCreate("s-eval");

    const allowed = [_][]const u8{ "eval", "read", "edit" };
    const base_ctx: eval_bridge.EvalContext = .{
        .engine = &engine,
        .gpa = gpa,
        .cfg = &cfg,
        .mcp_bridge = &empty_mcp,
        .vfs = vfs,
        .session_id = "s-eval",
        .session_cwd = tmp_path,
        .turn_num = 1,
        .allowed_tools = &allowed,
        .client = mock.client(),
        .cancel_flag = &cancel,
    };

    // 1. Persist `defn!` + file-provenance `def` via `(tool/call "read" ...)`.
    var r1 = try eval_bridge.execEval(base_ctx,
        \\{"code":"(defn! inc2 [x] (+ x 2)) (def note (:output (tool/call \"read\" {:path \"note.txt\"}))) (inc2 40)"}
    );
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r1.exit_code);
    try std.testing.expectEqualStrings("42", r1.output);

    // 2. Host `edit` on `note.txt` marks `note` STALE; reading `note` emits explicit warning and `(fresh? 'note)` is false.
    var ed = try engine.executeToolGuarded(
        gpa,
        &cfg,
        "s-eval",
        tmp_path,
        "edit",
        "{\"path\":\"note.txt\",\"old_text\":\"version-one\",\"new_text\":\"version-two\"}",
        mock.client(),
    );
    defer ed.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), ed.exit_code);

    var r2 = try eval_bridge.execEval(base_ctx,
        \\{"code":"{:fresh (fresh? 'note) :val note :fn (inc2 10)}"}
    );
    defer r2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r2.exit_code);
    try std.testing.expect(std.mem.find(u8, r2.output, "[warn: read STALE binding 'note'") != null);
    try std.testing.expect(std.mem.find(u8, r2.output, ":fresh false") != null);
    try std.testing.expect(std.mem.find(u8, r2.output, ":fn 12") != null);

    // 3. ToolGate blocks disallowed `bash` and recursive `eval`; dry_run skips disk `edit`.
    var r3 = try eval_bridge.execEval(base_ctx,
        \\{"code":"{:bash (:ok (tool/call \"bash\" {:cmd \"echo hi\"})) :rec (:ok (tool/call \"eval\" {:code \"1\"}))}"}
    );
    defer r3.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r3.exit_code);
    try std.testing.expect(std.mem.find(u8, r3.output, ":bash false") != null);
    try std.testing.expect(std.mem.find(u8, r3.output, ":rec false") != null);

    var r_dry = try eval_bridge.execEval(base_ctx,
        \\{"dry_run":true,"code":"(tool/call \"edit\" {:path \"note.txt\" :old_text \"version-two\" :new_text \"MUTATED\"})"}
    );
    defer r_dry.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_dry.exit_code);
    try std.testing.expect(std.mem.find(u8, r_dry.output, ":dry_run true") != null);
    const disk_after = try tmp.dir.readFileAlloc(io, "note.txt", gpa, .limited(1024));
    defer gpa.free(disk_after);
    try std.testing.expectEqualStrings("version-two\n", disk_after);

    // 4. First-class ImageRef load + explicit (img/view ...) attaches base64 URI to ToolResult.images.
    var r_img_hidden = try eval_bridge.execEval(base_ctx,
        \\{"code":"(def im (img/load \"shot.png\")) (:w im)"}
    );
    defer r_img_hidden.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_img_hidden.exit_code);
    try std.testing.expectEqualStrings("128", r_img_hidden.output);
    try std.testing.expectEqual(@as(usize, 0), r_img_hidden.images.len);

    var r_img_view = try eval_bridge.execEval(base_ctx,
        \\{"code":"(img/view im)"}
    );
    defer r_img_view.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_img_view.exit_code);
    try std.testing.expectEqual(@as(usize, 1), r_img_view.images.len);
    try std.testing.expect(std.mem.startsWith(u8, r_img_view.images[0], "data:image/png;base64,"));

    // 5. Auto-spill > 4 KiB saves into *1 with shape summary and next turn reads *1.
    var r_big = try eval_bridge.execEval(base_ctx,
        \\{"code":"(map #(hash-map :id % :pad \"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\") (range 150))"}
    );
    defer r_big.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_big.exit_code);
    try std.testing.expect(std.mem.find(u8, r_big.output, "[spilled -> *1 |") != null);
    try std.testing.expect(std.mem.find(u8, r_big.output, "vec[150] of") != null);

    var r_follow = try eval_bridge.execEval(base_ctx,
        \\{"code":"(count *1)"}
    );
    defer r_follow.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_follow.exit_code);
    try std.testing.expectEqualStrings("150", r_follow.output);
}

test "eval #24: McpPool mode=.eval hidden from LLM schemas, mcp/batch, /void/scripts & promote" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var eng = try core.Engine.init(gpa, io, root_path, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "sys");
    defer gpa.free(sid);

    const script =
        \\cid=2
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","instructions":"Eval-only MCP."}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"echo","description":"Echo","inputSchema":{"type":"object","properties":{}}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s\n' '{"jsonrpc":"2.0","id":' "$cid" ',"result":{"content":[{"type":"text","text":"{\"pong\":true}"}]}}'
        \\      ;;
        \\  esac
        \\done
    ;
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    const specs = [_]tools.config.McpServerSpec{.{ .name = "demo", .exec = &argv, .mode = .eval }};

    var cfg = try eng.tools_reg.loadConfig(gpa, root_path);
    defer cfg.deinit();
    var bridge = try core.mcp_bridge_mod.McpBridge.fromPool(gpa, &eng.mcp_pool, &specs, root_path);
    defer bridge.deinit(gpa);

    // mode = .eval must NOT appear in top-level LLM schemas (zero schema bloat).
    const schemas = try eng.buildToolSchemas(gpa, &cfg, &bridge, &.{});
    defer gpa.free(schemas);
    for (schemas) |sc| {
        try std.testing.expect(!std.mem.eql(u8, sc.name, "mcp_demo_echo"));
    }

    const vfs = try eng.workspaces.getOrCreate(sid);
    try vfs.setScriptDirs(root_path, null);
    var mock: llm.MockClient = .{ .replies = &.{} };
    var cancel = std.atomic.Value(bool).init(false);
    const ctx: eval_bridge.EvalContext = .{
        .engine = &eng,
        .gpa = gpa,
        .cfg = &cfg,
        .mcp_bridge = &bridge,
        .vfs = vfs,
        .session_id = sid,
        .session_cwd = root_path,
        .client = mock.client(),
        .cancel_flag = &cancel,
    };

    // Call mcp/batch + write scratch script + promote to .tau/scripts + read via /void/scripts/.
    var r_batch = try eval_bridge.execEval(ctx,
        \\{"code":"(do (void/write \"/void/self/scratch/helper.clj\" \"(defn! dbl [x] (* x 2))\") (mcp/batch [{:server \"demo\" :tool \"echo\" :args {:a 1}} [\"demo\" \"echo\" {:a 2}]]))"}
    );
    defer r_batch.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_batch.exit_code);
    try std.testing.expect(std.mem.find(u8, r_batch.output, ":pong true") != null);

    const dest = try vfs.promoteScratch("main", "/void/self/scratch/helper.clj", "helper");
    defer gpa.free(dest);
    try std.testing.expect(std.mem.endsWith(u8, dest, ".tau/scripts/helper.clj"));

    const loaded = try vfs.readAlloc("main", "/void/scripts/helper.clj", null, null, 0);
    defer gpa.free(loaded);
    try std.testing.expectEqualStrings("(defn! dbl [x] (* x 2))", loaded);

    const st = vfs.statsSnapshot("main", 0);
    try std.testing.expectEqual(@as(u32, 1), st.scratch_files);
    try std.testing.expect(st.scratch_bytes > 0);

    // tau-lang v2 (#34): eval blobs ($old/$new), raw strings, JSON literals, and persistent defmacro! across turns.
    var r_defm = try eval_bridge.execEval(ctx,
        \\{"code":"(defmacro! wrap-ok [& body] `{\"ok\": true, \"val\": (do ~@body)})"}
    );
    defer r_defm.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_defm.exit_code);

    var r_use = try eval_bridge.execEval(ctx,
        \\{"code":"(wrap-ok (str $head \"|\" #[raw \"x\"]# \"|\" $tail))","blobs":{"head":"H","tail":"T"}}
    );
    defer r_use.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_use.exit_code);
    try std.testing.expect(std.mem.find(u8, r_use.output, ":ok true") != null);
    try std.testing.expect(std.mem.find(u8, r_use.output, "H|raw \\\"x\\\"|T") != null);
}
