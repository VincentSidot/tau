//! End-to-end deterministic tests for `/void/` mount (`#20`) and `eval` + `ValueStore`
//! + `ToolGate` + `:dry-run` + `ImageRef` / `(img/view ...)` + auto-spill (`#22`).

const std = @import("std");
const llm = @import("llm");
const tools = @import("tools");
const core = @import("root.zig");
const compact_mod = @import("compact.zig");
const eval_ctx_mod = @import("eval_ctx.zig");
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

test "eval first-class (sh ...) auto-spills >32KiB output and (fs/* ...) obeys eval-only vs narrow ToolGate (#35)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/hello.zig", .data = "const greeting = \"old\";\nconst marker = 42;\n" });
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var eng = try core.Engine.init(gpa, io, root_path, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(root_path, "mock", @import("protocol").prompts.eval_only);
    defer gpa.free(sid);

    var cfg = try eng.tools_reg.loadConfig(gpa, root_path);
    defer cfg.deinit();
    var empty_mcp: core.mcp_bridge_mod.McpBridge = .{};
    defer empty_mcp.deinit(gpa);
    const vfs = try eng.workspaces.getOrCreate(sid);
    var mock: llm.MockClient = .{ .replies = &.{} };
    var cancel = std.atomic.Value(bool).init(false);

    // 1. Pure eval-only mode (`allowed_tools = ["eval"]`) unlocks (sh ...) and (fs/* ...) via ToolGate.
    const eval_only_tools = [_][]const u8{"eval"};
    const eval_ctx: eval_bridge.EvalContext = .{
        .engine = &eng,
        .gpa = gpa,
        .cfg = &cfg,
        .mcp_bridge = &empty_mcp,
        .vfs = vfs,
        .session_id = sid,
        .session_cwd = root_path,
        .allowed_tools = &eval_only_tools,
        .client = mock.client(),
        .cancel_flag = &cancel,
    };

    var r_fs = try eval_bridge.execEval(eval_ctx,
        \\{"code":"(do (def g (fs/glob \"**/*.zig\")) (def m (fs/grep \"marker\" \".\" {:glob \"*.zig\"})) (def e (fs/edit \"sub/hello.zig\" $old $new)) (def w (fs/write \"out.json\" (json/encode {:ok true :n 7}))) (def rd (fs/read \"sub/hello.zig\")) (def j (json/parse (:content (fs/read \"out.json\")))) {:glob (:files g) :grep-line (:line (first (:matches m))) :edit-ok (:ok e) :write-ok (:ok w) :json-n (:n j) :raw-start (starts-with? (:content rd) \"const \") :re-lit (some? (re-find #\"const\\s+greeting\" (:content rd)))})","blobs":{"old":"const greeting = \"old\";","new":"const greeting = \"updated\";"}}
    );
    defer r_fs.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_fs.exit_code);
    try std.testing.expect(std.mem.find(u8, r_fs.output, "sub/hello.zig") != null);
    try std.testing.expect(std.mem.find(u8, r_fs.output, ":grep-line 2") != null);
    try std.testing.expect(std.mem.find(u8, r_fs.output, ":edit-ok true") != null);
    try std.testing.expect(std.mem.find(u8, r_fs.output, ":write-ok true") != null);
    try std.testing.expect(std.mem.find(u8, r_fs.output, ":json-n 7") != null);
    try std.testing.expect(std.mem.find(u8, r_fs.output, ":raw-start true") != null);
    try std.testing.expect(std.mem.find(u8, r_fs.output, ":re-lit true") != null);

    // 2. `(sh ...)` buffers >32 KiB without killing the process, splits stderr, and spills log_path.
    var r_sh = try eval_bridge.execEval(eval_ctx,
        \\{"code":"(let [r (sh $cmd)] {:ok (:ok r) :exit (:exit r) :big (> (:bytes r) 40000) :tail (includes? (:stdout r) \"line-2500\") :err (includes? (:stderr r) \"TAIL_ERR\") :has-log (some? (:log_path r))})","blobs":{"cmd":"awk 'BEGIN{for(i=1;i<=2500;i++) print \"line-\" i \"-xxxxxxxxxxxxxxxx\"}' && echo TAIL_ERR >&2"}}
    );
    defer r_sh.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_sh.exit_code);
    try std.testing.expect(std.mem.find(u8, r_sh.output, ":ok true") != null);
    try std.testing.expect(std.mem.find(u8, r_sh.output, ":exit 0") != null);
    try std.testing.expect(std.mem.find(u8, r_sh.output, ":big true") != null);
    try std.testing.expect(std.mem.find(u8, r_sh.output, ":tail true") != null);
    try std.testing.expect(std.mem.find(u8, r_sh.output, ":err true") != null);
    try std.testing.expect(std.mem.find(u8, r_sh.output, ":has-log true") != null);

    // 3. Narrow multi-tool scope `["eval", "read"]` strictly blocks `(sh ...)` and `(fs/edit ...)`.
    const ro_tools = [_][]const u8{ "eval", "read" };
    var ro_ctx = eval_ctx;
    ro_ctx.allowed_tools = &ro_tools;
    var r_ro = try eval_bridge.execEval(ro_ctx,
        \\{"code":"{:sh (:ok (sh \"echo hi\")) :edit (:ok (fs/edit \"sub/hello.zig\" \"a\" \"b\")) :read (:ok (fs/read \"sub/hello.zig\"))}"}
    );
    defer r_ro.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ro.exit_code);
    try std.testing.expect(std.mem.find(u8, r_ro.output, ":sh false") != null);
    try std.testing.expect(std.mem.find(u8, r_ro.output, ":edit false") != null);
    try std.testing.expect(std.mem.find(u8, r_ro.output, ":read true") != null);
}

test "model-aware compaction: (ctx/status), append-only 70% nudge, and (ctx/compact :keep-images :last-1) (#36)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var eng = try core.Engine.init(gpa, io, root_path, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "System immutable prompt");
    defer gpa.free(sid);

    // Seed 2 prior images on the session so `:keep-images :last-1` keeps only the newest image.
    const img_a = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    const img_b = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
    const usr1 = try eng.store.appendNode(sid, .{ .id = "", .kind = .user, .content = "First image", .images = &.{img_a} });
    defer gpa.free(usr1);
    const a1 = try eng.store.appendNode(sid, .{ .id = "", .kind = .assistant, .content = "Noted first." });
    defer gpa.free(a1);
    const usr2 = try eng.store.appendNode(sid, .{ .id = "", .kind = .user, .content = "Second image", .images = &.{img_b} });
    defer gpa.free(usr2);
    const a2 = try eng.store.appendNode(sid, .{ .id = "", .kind = .assistant, .content = "Noted second." });
    defer gpa.free(a2);

    // Seed max_ctx = 100_000 on tracker so step 0 (75_000 prompt tokens) crosses 70% nudge.
    eng.ctx_tracker.recordUsage(sid, 0, 100_000);

    var refs_before = try eng.store.loadRefs(sid);
    defer refs_before.deinit();
    const ns_before = try gpa.dupe(u8, refs_before.refs.neutrino_ns);
    defer gpa.free(ns_before);

    const Driver = struct {
        step: u32 = 0,
        saw_status_nudge: bool = false,
        saw_compacted_branch: bool = false,
        saw_rotated_ns: bool = false,
        saw_single_kept_img: bool = false,
        ns_before_ref: []const u8,

        fn client(self: *@This()) llm.Client {
            return llm.mock.callbackClient(@This(), self, complete);
        }

        fn complete(
            self: *@This(),
            alloc: std.mem.Allocator,
            req: llm.ChatRequest,
            _: ?llm.DeltaSink,
            _: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
            defer self.step += 1;
            if (self.step == 0) {
                var r = try llm.mock.singleToolCallResult(alloc, "tc_status", "eval", "{\"code\":\"(ctx/status)\"}");
                r.prompt_tokens = 75_000;
                return r;
            }
            if (self.step == 1) {
                // Verify the tool output from step 0 contains ctx/status + append-only 70% nudge footer.
                const last = req.nodes[req.nodes.len - 1];
                if (last.kind == .tool and last.content != null) {
                    const c = last.content.?;
                    if (std.mem.find(u8, c, ":pct 75") != null and
                        std.mem.find(u8, c, ":images 2") != null and
                        std.mem.find(u8, c, "[ctx notice: 75% context") != null)
                    {
                        self.saw_status_nudge = true;
                    }
                }
                var r = try llm.mock.singleToolCallResult(
                    alloc,
                    "tc_compact",
                    "eval",
                    "{\"code\":\"(ctx/compact {:summary \\\"Preserved milestone state\\\" :keep-images :last-1 :pin-vars ['state]})\"}",
                );
                r.prompt_tokens = 78_000;
                return r;
            }
            // Step 2: should receive fresh compacted branch `[meta, system, compact(+img_b)]` on rotated namespace!
            if (req.cache_namespace) |ns| {
                if (!std.mem.eql(u8, ns, self.ns_before_ref)) self.saw_rotated_ns = true;
            }
            var non_meta: usize = 0;
            var compact_node: ?@import("protocol").SessionNode = null;
            for (req.nodes) |n| {
                if (n.kind == .meta) continue;
                non_meta += 1;
                if (n.kind == .compact) compact_node = n;
            }
            if (non_meta == 2 and compact_node != null) {
                const cn = compact_node.?;
                const c = cn.content orelse "";
                if (std.mem.find(u8, c, "Preserved milestone state") != null and
                    std.mem.find(u8, c, "[pinned eval vars: state]") != null)
                {
                    self.saw_compacted_branch = true;
                }
                if (cn.images.len == 1 and std.mem.eql(u8, cn.images[0], img_b)) {
                    self.saw_single_kept_img = true;
                }
            }
            return llm.mock.textResult(alloc, "Continued cleanly on fresh compacted context.");
        }
    };

    var driver = Driver{ .ns_before_ref = ns_before };
    var cancel = std.atomic.Value(bool).init(false);
    var outcome = try eng.runTurn(gpa, sid, .{ .content = "Check context and compact cleanly" }, driver.client(), null, &cancel);
    defer outcome.deinit(gpa);

    try std.testing.expect(driver.saw_status_nudge);
    try std.testing.expect(driver.saw_compacted_branch);
    try std.testing.expect(driver.saw_rotated_ns);
    try std.testing.expect(driver.saw_single_kept_img);

    const vfs = eng.workspaces.getExisting(sid).?;
    const comp_view = try vfs.readAlloc("main", "/void/self/compaction", null, null, 0);
    defer gpa.free(comp_view);
    try std.testing.expect(std.mem.find(u8, comp_view, "compactions: 1") != null);
    try std.testing.expect(std.mem.find(u8, comp_view, "kept_images: 1") != null);
}

test "hardened runCompact replaces oversized tool outputs and runs cut_off_retry on max_tokens (#36)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var eng = try core.Engine.init(gpa, io, root_path, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "System prompt");
    defer gpa.free(sid);

    // Append an oversized 6 KiB tool output so `runCompact` must replace it with a compact placeholder.
    const big_tool = try gpa.alloc(u8, 6000);
    defer gpa.free(big_tool);
    @memset(big_tool, 'X');
    const usr1 = try eng.store.appendNode(sid, .{ .id = "", .kind = .user, .content = "Run big tool" });
    defer gpa.free(usr1);
    const t1 = try eng.store.appendNode(sid, .{ .id = "", .kind = .tool, .call_id = "c1", .tool_name = "bash", .content = big_tool, .exit_code = 0 });
    defer gpa.free(t1);

    const CompactMock = struct {
        calls: u32 = 0,
        saw_placeholder: bool = false,
        saw_reasoning_off: bool = false,

        fn client(self: *@This()) llm.Client {
            return llm.mock.callbackClient(@This(), self, complete);
        }

        fn complete(
            self: *@This(),
            alloc: std.mem.Allocator,
            req: llm.ChatRequest,
            _: ?llm.DeltaSink,
            _: *const std.atomic.Value(bool),
        ) llm.Error!llm.CompletionResult {
            self.calls += 1;
            if (req.reasoning_effort) |re| {
                if (std.mem.eql(u8, re, "off")) self.saw_reasoning_off = true;
            }
            for (req.nodes) |n| {
                if (n.kind == .tool and n.content != null) {
                    if (std.mem.find(u8, n.content.?, "omitted") != null and n.content.?.len < 2048) {
                        self.saw_placeholder = true;
                    }
                }
            }
            if (self.calls == 1) {
                var cut = try llm.mock.textResult(alloc, "Truncated partial summary...");
                cut.stop_reason = .max_tokens;
                return cut;
            }
            return llm.mock.textResult(alloc, "- Goal: done\n- Files: clean");
        }
    };

    var cmock = CompactMock{};
    var cancel = std.atomic.Value(bool).init(false);
    var out = try eng.runCompact(gpa, sid, .{}, cmock.client(), &cancel);
    defer out.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 2), cmock.calls);
    try std.testing.expect(cmock.saw_placeholder);
    try std.testing.expect(cmock.saw_reasoning_off);
    try std.testing.expectEqualStrings("- Goal: done\n- Files: clean", out.summary);
}

test "runCompact and commitModelCompact re-inject MCP instructions after summary (#58)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    const tau_dir = try gpa.print("{s}/.tau", .{root_path});
    defer gpa.free(tau_dir);
    try std.Io.Dir.cwd().createDirPath(io, tau_dir);

    const write_file = struct {
        fn w(io_: std.Io, path: []const u8, body: []const u8) !void {
            var f = try std.Io.Dir.cwd().createFile(io_, path, .{ .truncate = true });
            defer f.close(io_);
            var buf: [1024]u8 = undefined;
            var wr = f.writer(io_, &buf);
            try wr.interface.writeAll(body);
            try wr.interface.flush();
        }
    }.w;

    const script_path = try gpa.print("{s}/mock_mcp.sh", .{root_path});
    defer gpa.free(script_path);
    try write_file(io, script_path,
        \\cid=2
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","instructions":"Essential rule X"}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"knowledge","description":"KB","inputSchema":{"type":"object","properties":{}}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      cid=$((cid + 1))
        \\      printf '%s%d%s\n' '{"jsonrpc":"2.0","id":' "$cid" ',"result":{"isError":true,"content":[{"type":"text","text":"dlp_violation"}]}}'
        \\      ;;
        \\  esac
        \\done
        \\
    );

    const mcp_zon_path = try gpa.print("{s}/.tau/mcp.zon", .{root_path});
    defer gpa.free(mcp_zon_path);
    const mcp_zon_body = try gpa.print(
        \\.{{
        \\    .servers = .{{
        \\        .{{
        \\            .name = "kerr",
        \\            .exec = .{{ "/bin/sh", "{s}" }},
        \\            .mode = .eval,
        \\            .scope = .global,
        \\        }},
        \\    }},
        \\}}
        \\
    ,
        .{script_path},
    );
    defer gpa.free(mcp_zon_body);
    try write_file(io, mcp_zon_path, mcp_zon_body);

    var eng = try core.Engine.init(gpa, io, root_path, null);
    defer eng.deinit();
    const sid = try eng.store.createSession(root_path, "qwen4-35b-a3b", "System prompt");
    defer gpa.free(sid);

    // Verify eval `(mcp/call ...)` surfaces `isError: true` as `:ok false` with `:error "dlp_violation"`.
    {
        var cfg = try eng.tools_reg.loadConfig(gpa, root_path);
        defer cfg.deinit();
        try std.testing.expectEqual(@as(usize, 1), cfg.mcp_servers.len);
        try std.testing.expectEqual(tools.config.McpScope.global, cfg.mcp_servers[0].scope);

        var bridge = try core.mcp_bridge_mod.McpBridge.fromPool(gpa, &eng.mcp_pool, cfg.mcp_servers, root_path);
        defer bridge.deinit(gpa);
        const vfs = try eng.workspaces.getOrCreate(sid);
        var noop_mock: llm.MockClient = .{ .replies = &.{} };
        var cancel0 = std.atomic.Value(bool).init(false);
        var er = try eval_bridge.execEval(.{
            .engine = &eng,
            .gpa = gpa,
            .cfg = &cfg,
            .mcp_bridge = &bridge,
            .vfs = vfs,
            .session_id = sid,
            .session_cwd = root_path,
            .client = noop_mock.client(),
            .cancel_flag = &cancel0,
        }, "{\"code\":\"(mcp/call \\\"kerr\\\" \\\"knowledge\\\" {})\"}");
        defer er.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), er.exit_code);
        try std.testing.expect(std.mem.find(u8, er.output, ":ok false") != null);
        try std.testing.expect(std.mem.find(u8, er.output, "dlp_violation") != null);
    }

    // Turn 1: injects MCP instructions right after immutable position-0 system prompt.
    var replies = [_]llm.MockReply{
        .{ .content = "First answer." },
        .{ .content = "Compacted summary from runCompact." },
    };
    var mock: llm.MockClient = .{ .replies = &replies };
    var cancel = std.atomic.Value(bool).init(false);
    var t1 = try eng.runTurn(gpa, sid, .{ .content = "Hello" }, mock.client(), null, &cancel);
    defer t1.deinit(gpa);

    // 1. Test `runCompact`: branch must be [system(n1), compact, system(MCP instructions)].
    var cmp1 = try eng.runCompact(gpa, sid, .{}, mock.client(), &cancel);
    defer cmp1.deinit(gpa);

    {
        var branch1 = try eng.store.linearizeHead(sid);
        defer branch1.deinit();
        var non_meta: [8]@import("protocol").SessionNode = undefined;
        var n_len: usize = 0;
        for (branch1.nodes) |n| {
            if (n.kind == .meta) continue;
            non_meta[n_len] = n;
            n_len += 1;
        }
        try std.testing.expectEqual(@as(usize, 3), n_len);
        try std.testing.expectEqual(@import("protocol").NodeKind.system, non_meta[0].kind);
        try std.testing.expectEqualStrings("System prompt", non_meta[0].content.?);
        try std.testing.expectEqual(@import("protocol").NodeKind.compact, non_meta[1].kind);
        try std.testing.expectEqual(@import("protocol").NodeKind.system, non_meta[2].kind);
        try std.testing.expect(std.mem.find(u8, non_meta[2].content.?, "Essential rule X") != null);
    }

    // Append a fresh user/assistant turn so `:keep-last 1` preserves it after MCP instructions.
    const usr2 = try eng.store.appendNode(sid, .{ .id = "", .kind = .user, .content = "Recent user turn" });
    defer gpa.free(usr2);
    const asst2 = try eng.store.appendNode(sid, .{ .id = "", .kind = .assistant, .content = "Recent assistant turn" });
    defer gpa.free(asst2);

    // 2. Test `commitModelCompact`: branch must be [system(n1), compact, system(MCP instructions), user, assistant].
    var model_summary = "Model-driven summary".*;
    const pending: eval_ctx_mod.PendingCompact = .{
        .summary = &model_summary,
        .keep_last = 1,
    };
    var cmp2 = try compact_mod.commitModelCompact(&eng, gpa, sid, &pending, mock.client());
    defer cmp2.deinit(gpa);

    {
        var branch2 = try eng.store.linearizeHead(sid);
        defer branch2.deinit();
        var non_meta: [8]@import("protocol").SessionNode = undefined;
        var n_len: usize = 0;
        for (branch2.nodes) |n| {
            if (n.kind == .meta) continue;
            non_meta[n_len] = n;
            n_len += 1;
        }
        try std.testing.expectEqual(@as(usize, 5), n_len);
        try std.testing.expectEqual(@import("protocol").NodeKind.system, non_meta[0].kind);
        try std.testing.expectEqualStrings("System prompt", non_meta[0].content.?);
        try std.testing.expectEqual(@import("protocol").NodeKind.compact, non_meta[1].kind);
        try std.testing.expect(std.mem.find(u8, non_meta[1].content.?, "Model-driven summary") != null);
        try std.testing.expectEqual(@import("protocol").NodeKind.system, non_meta[2].kind);
        try std.testing.expect(std.mem.find(u8, non_meta[2].content.?, "Essential rule X") != null);
        try std.testing.expectEqual(@import("protocol").NodeKind.user, non_meta[3].kind);
        try std.testing.expectEqualStrings("Recent user turn", non_meta[3].content.?);
        try std.testing.expectEqual(@import("protocol").NodeKind.assistant, non_meta[4].kind);
        try std.testing.expectEqualStrings("Recent assistant turn", non_meta[4].content.?);
    }
}
