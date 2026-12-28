//! Static compiled progressive-disclosure manuals mounted at `/void/manual/*` (`#20`).
//! Consumes 0 bytes of dynamic RAM and lets models discover `eval`, `/void/`, `mcp/*`,
//! `agent/*`, `img/*`, and `history/*` on demand without bloating the position-0 prompt.

const std = @import("std");

/// Available manual topic names under `/void/manual/<topic>`.
pub const topics = [_][]const u8{
    "index",
    "lisp",
    "void",
    "mcp",
    "agents",
    "img",
    "history",
    "loop",
    "cron",
};

const manual_index =
    \\# /void/manual — Progressive Discovery Index
    \\Read a topic with `read "/void/manual/<topic>"` or `(help :<topic>)` inside `eval`:
    \\- lisp    : Clojure-EDN subset, -> / ->>, (shape x), (def ...), (defn! ...), (try ...)
    \\- void    : /void/ RAM VFS (self, agents, groups, scripts), aliases & void/* tools
    \\- mcp     : mcp/servers, mcp/tools, mcp/schema, mcp/call, mcp/batch
    \\- agents  : zero-fork-cost agent/fork, spawn, pmap (+ :schema), groups, inbox, board
    \\- img     : first-class ImageRef, img/load, img/score, img/generate (macro-batch), img/view
    \\- history : compaction awareness & searching pre-compaction turns in /void/self/history
    \\- loop    : user-triggered /loop goal protocol — (loop/status), (loop/continue), (loop/done)
    \\- cron    : self-modifying persistent scheduler — cron/create, update, self, pause, cancel, wake
    \\
;

const manual_lisp =
    \\# /void/manual/lisp — tau-lang (Clojure-EDN v2) Data & Macro Runtime (`eval`)
    \\Forms: def, defn, defn! (persistent AST), defmacro, defmacro! (pure bounded macros),
    \\       undef, let, fn ([a & rest]), #(...), if, when, cond, do, and, or, ->, ->>, load, try/catch.
    \\Syntax: raw strings #[...]# / #=[...]=#, regex literals #"...", first-class JSON literals {"k": v, "n": null},
    \\       named blobs $name (from eval {"blobs": {"name": "..."}}), quasiquote `(~x ~@xs).
    \\Macros: pure & budget-bounded (no host calls during expansion), gensym, macroexpand-1, macroexpand,
    \\       list, cons, apply, symbol, keyword, list?, vec?, map?, symbol?, keyword?, string?, number?, fn?.
    \\Host : (sh "cmd" {:cwd :timeout-ms :elevation}) -> {:ok :exit :stdout :stderr :output :bytes :log_path?} (2 MiB cap, spills >16 KiB),
    \\       (fs/read path {:offset :limit :numbered}), (fs/write path content), (fs/edit path old new), (fs/glob pat [dir]), (fs/grep pat [path] {:glob :limit}).
    \\Data : get, get!, get-in, get-in!, assoc, dissoc, merge, select-keys, keys, vals,
    \\       map, filter, remove, reduce, keep, mapcat, flatten, distinct, take, drop,
    \\       sort-by, group-by, frequencies, partition, zipmap, some, every?, range, reverse.
    \\Text : str, subs, join, split, trim, lower-case, upper-case, replace,
    \\       re-find, re-seq, re-matches (linear NFA), json/parse, json/encode.
    \\Types: strict runtime types (no silent coercions), (shape x), (assert-shape x {:k :int}),
    \\       (fresh? 'var), (meta 'var), *1/*2/*3 auto-spill for results > 4 KiB.
    \\Example:
    \\  (defmacro with-default [fallback & body] `(try (do ~@body) (catch _ ~fallback)))
    \\  (def issues {:ttl-ms 60000} (:data (mcp/call "github" "list_issues" {"state": "open"})))
    \\  (->> issues (filter #(= (:label %) "bug")) (map #(select-keys % [:id :title])) (take 10))
    \\
;

const manual_void =
    \\# /void/manual/void — RAM VFS (`/void/`)
    \\Tree:
    \\  /void/self/       : scratch/ (R/W), media/ (R/W), status, permissions, env, inbox, history/
    \\  /void/agents/<id>/: status, scratch/, media/, result (RO); inbox (WO append-only)
    \\  /void/groups/<g>/ : manifest (RO), board (append-only), shared/ (CAS R/W), media/ (R/W)
    \\  /void/scripts/    : project playbooks from .tau/scripts/ (RO)
    \\Aliases inside void/*: "scratch/a.clj", "@a1/status", "#g1/board".
    \\Primitives: void/tree, void/ls, void/read, void/write, void/append,
    \\            void/patch, void/update (atomic CAS), void/rm, void/grep.
    \\
;

const manual_mcp =
    \\# /void/manual/mcp — Progressive MCP Discovery & Calls
    \\- (mcp/servers)                     -> list configured server names
    \\- (mcp/tools "srv")                 -> [{:name :description}]
    \\- (mcp/schema "srv" "tool")         -> JSON inputSchema map
    \\- (mcp/call "srv" "tool" {:arg 1})  -> {:ok true :data ... :images [ImageRef...]}
    \\- (mcp/batch [["srv" "t" {...}]])   -> bounded parallel batch
    \\MCP image blocks are stored in /void/self/media/ as ImageRef; call (img/view im) to inspect.
    \\
;

const manual_agents =
    \\# /void/manual/agents — Zero-Fork-Cost Orchestration & Groups
    \\- (agent/group "name") / (agent/group-close "name") -> creates /void/groups/<gid>/ & evicts grp:<gid> KV cache
    \\- (agent/fork {:task "..." :tools ["read"] :thinking :low :group gid :latent-steps 4 :include-entropy true :schema {...}})
    \\- (agent/spawn {:task "..." :tools ["read"] :thinking :low :group gid}) -> clean context without inherited history
    \\- (agent/pmap items (fn [x] {:task (str "Audit " x) :schema {:file :string :ok :bool}}) {:concurrency 4})
    \\- (agent/list) | (agent/status id) | (agent/send id "msg") | (agent/post gid "msg") | (agent/read-board gid)
    \\- (agent/await id|[ids] {:mode :all|:any :timeout-ms 20000}) | (agent/cancel id)
    \\- (agent/kv-fork sid) | (agent/kv-merge [sid1 sid2] sep) | (sys/status)
    \\
;

const manual_img =
    \\# /void/manual/img — Multimodal-First Image Pipeline
    \\ImageRef values (#img{:id :path :w :h :mime :bytes}) hold zero-copy RAM handles.
    \\- (img/load path) -> ImageRef (workspace or /void/**/media/)
    \\- (img/save im "/void/groups/g1/media/best.png") -> zero-copy share
    \\- (img/info im) -> {:w :h :mime :bytes :path}
    \\- (img/generate {:prompt "..." :seeds [1 2 3 4] | :n 4 :size "1024x1024" :steps 6}) -> 1-call macro-batch [ImageRef...]
    \\- (img/edit {:image im :prompt "..." :mask m? :denoise 0.65}) -> edited ImageRef
    \\- (img/score im|[im1 im2] ["crit1" "crit2"]) -> 1-pass single or batch ViT VQAScore
    \\- (vram/workflow {:preset "image" | :rules [...]}) -> predictive VRAM transition rules
    \\- (img/view im|[ims]) -> explicitly attaches image(s) to VLM context (max 4 per eval)
    \\
;

const manual_history =
    \\# /void/manual/history — Compaction Awareness, Context Control & Past Turn Search
    \\Read /void/self/compaction to see context usage and compacted node ranges.
    \\- (ctx/status)                                        -> {:prompt-tokens :max-ctx :pct :images :turns :compactions}
    \\- (ctx/compact {:summary "..." :keep-last 1 :keep-images :last-1 :pin-vars ['x]})
    \\  Stages zero-LLM compaction (commits atomically after tool batch onto a fresh KV cache;
    \\  :keep-images accepts :none, :last-1, :all, or [ImageRef/path...]).
    \\All past turns remain searchable in /void/self/history/ (streamed from store, 0 extra RAM):
    \\- read "/void/self/history/index" or "/void/self/history/turns/<node_id>"
    \\- (history/search "pattern" {:roles [:user :assistant :tool] :limit 10 :mode :lexical})
    \\- (history/get "n14") -> full pre-compaction node map for shaping in eval
    \\
;

const manual_loop =
    \\# /void/manual/loop — Autonomous Goal Loop (`/loop`)
    \\When the user starts `/loop <goal>`, tau loops turns on this session (warm KV) until you finish.
    \\Read /void/self/loop or call inside `eval`:
    \\- (loop/status)                                -> {:active :iter :max-iters :goal :verify-cmd :notes}
    \\- (loop/continue {:note "checkpoint..."})      -> record progress note (survives compaction)
    \\- (loop/done {:summary "..." :evidence "..."}) -> signal completion (triggers --verify if configured)
    \\
;

const manual_cron =
    \\# /void/manual/cron — Programmable Self-Modifying Scheduler (`cron/*`)
    \\Triggers: {:every 30} (sec, >=5) | {:in 120} (one-shot) | {:cron "*/5 * * * *"} | {:every-turns 3}
    \\Modes:
    \\  :mode :eval  -> runs Lisp :code at 0 LLM cost; call (cron/wake "msg") or return {:wake true :msg "..."} to wake LLM
    \\  :mode :turn  -> runs LLM :prompt (:target :main|:subagent, :on-busy :skip|:queue|:steer, :reasoning "high")
    \\Self-modification & control (persisted across daemon restarts except --private):
    \\- (cron/create {:id "watch" :every 15 :max-iters 20 :mode :eval :state {:n 0} :code "..."})
    \\- (cron/update "watch" {:every 60 :max-iters 30 :every-turns 4 :state {...} :prompt "..." :code "..."})
    \\- (cron/self)         -> inside a running job, returns {:id :iter :remaining :every :state ...}
    \\- (cron/pause id) | (cron/resume id) | (cron/cancel id)
    \\- (cron/list) | (cron/get id) | (cron/history id) | (cron/wake "msg")
    \\Read /void/self/cron for a quick RO summary of active jobs.
    \\
;

/// Returns the static manual content for `topic` (empty string maps to `index`), or `null`.
pub fn readTopic(topic: []const u8) ?[]const u8 {
    if (topic.len == 0 or std.mem.eql(u8, topic, "index")) return manual_index;
    if (std.mem.eql(u8, topic, "lisp")) return manual_lisp;
    if (std.mem.eql(u8, topic, "void")) return manual_void;
    if (std.mem.eql(u8, topic, "mcp")) return manual_mcp;
    if (std.mem.eql(u8, topic, "agents") or std.mem.eql(u8, topic, "agent")) return manual_agents;
    if (std.mem.eql(u8, topic, "img") or std.mem.eql(u8, topic, "image")) return manual_img;
    if (std.mem.eql(u8, topic, "history")) return manual_history;
    if (std.mem.eql(u8, topic, "loop")) return manual_loop;
    if (std.mem.eql(u8, topic, "cron") or std.mem.eql(u8, topic, "schedule")) return manual_cron;
    return null;
}

test "readTopic serves all documented progressive-disclosure topics" {
    for (topics) |t| {
        const text = readTopic(t) orelse return error.TestUnexpectedResult;
        try std.testing.expect(text.len > 40);
    }
    try std.testing.expect(readTopic("nonexistent") == null);
}
