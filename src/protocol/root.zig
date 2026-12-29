//! Shared wire protocol types and endpoint parsing between `tau` CLI and `tau daemon`.
//! Pure data definitions with zero business logic.

const std = @import("std");

/// Zero-allocation scoped logging runtime (`TAU_LOG` filtering + TUI-safe sink).
pub const logging = @import("log.zig");
/// Shared low-level HTTP/1.1 wire, chunked transfer, raw FD, and stdio helpers.
pub const wire = @import("wire.zig");
/// Zero-allocation stack-buffer formatting helpers (tokens, bytes, durations).
pub const fmt = @import("fmt.zig");
/// UTF-8 character-safe byte-cap truncation helper (`#64`).
pub const truncateUtf8 = fmt.truncateUtf8;
/// Single canonical formatter for async task completion reports sent to the model (`#93`).
pub const formatAsyncTaskReport = fmt.formatAsyncTaskReport;
/// Minimal zero-allocation PNG signature and `IHDR` dimension parser.
pub const png_meta = @import("png_meta.zig");
/// PNG codec shared by the drawing tools and the terminal.
pub const png = @import("png.zig");
/// Generation stop diagnostics (`StopReason`, `LoopMetrics`, `#30`).
pub const stop = @import("stop.zig");
/// Wire types for `/loop` (`#28`) and `cron/*` (`#29`) autonomy features.
pub const autonomy = @import("autonomy.zig");
/// Built-in position-0 system prompt presets.
pub const prompts = @import("prompts.zig");
/// Client-side Computer Use IPC types and `desktop` `client_tool` schema (`#41`).
pub const desktop = @import("desktop.zig");
/// Named modes and per-model execution profiles wire types (`#52`).
pub const modes = @import("modes.zig");
/// Dictated UTF-8 byte spans validation and trim-shifting helpers (`#85`).
pub const dictated = @import("dictated.zig");
/// Re-exported dictated byte range type (`#85`).
pub const DictatedSpan = dictated.DictatedSpan;
/// Daemon-wide events and notification wire types (`#56`).
pub const notify = @import("notify.zig");
/// Encrypted-at-rest session vault & Neutrino L3 KV key wire types (`#32`).
pub const vault = @import("vault.zig");
/// Persisted step timelines, `TaskAction`, and cross-session search wire types (`#50`, `#51`).
pub const timeline = @import("timeline.zig");
/// Per-session live progress wire types (`#100`, `neutrino#188`).
pub const progress_wire = @import("progress.zig");
/// Canonical step category (`#50`).
pub const StepKind = timeline.StepKind;
/// Granular termination reason (`Neutrino #156` / `tau #30`).
pub const StopReason = stop.StopReason;
/// Repetition loop detector metrics (`Neutrino #156` / `tau #30`).
pub const LoopMetrics = stop.LoopMetrics;

const Allocator = std.mem.Allocator;

/// Current semantic version of `tau`.
pub const version: []const u8 = "0.2.0";

/// Default Neutrino Unified AI Daemon URL (`neutrino.service`, `#27`).
pub const default_neutrino_url: []const u8 = "http://127.0.0.1:13703";

/// Default position-0 system prompt (re-exported from `prompts.zig`).
pub const default_system_prompt: []const u8 = prompts.default;

/// Parsed TCP `host:port` endpoint.
pub const HostPort = struct {
    host: []const u8,
    port: u16,
};

/// Transport endpoint for talking to `tau daemon` (Unix domain socket or TCP).
pub const Endpoint = union(enum) {
    unix: []const u8,
    tcp: HostPort,
};

/// Payload returned by `GET /health`.
pub const HealthResponse = struct {
    status: []const u8,
    version: []const u8,
    neutrino_url: []const u8,
    sessions: u32,
    tools: u32,
};

/// Summary entry returned by `GET /tools`.
pub const ToolSummary = struct {
    name: []const u8,
    description: []const u8,
    source: []const u8,
    gpu_vram_mib: u64 = 0,
};

/// Payload returned by `GET /tools`.
pub const ToolsResponse = struct {
    tools: []const ToolSummary,
};

/// Standard JSON error envelope returned by daemon HTTP endpoints.
pub const ErrorResponse = struct {
    @"error": []const u8,
};

/// One tool call emitted by the assistant and stored in session history.
pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8,
};

/// Kind of immutable node stored in a session's JSONL tree.
pub const NodeKind = enum {
    meta,
    system,
    user,
    assistant,
    tool,
    compact,
    heard,
};

/// One append-only node in `~/.local/share/tau/sessions/<id>.jsonl`.
pub const SessionNode = struct {
    id: []const u8,
    parent: ?[]const u8 = null,
    ts: i64 = 0,
    kind: NodeKind,
    content: ?[]const u8 = null,
    /// Optional model-only context note kept separate from user `content` (`#70`).
    note: ?[]const u8 = null,
    /// Optional UTF-8 byte ranges inside `content` produced by speech recognition (`#85`).
    dictated: ?[]const DictatedSpan = null,
    /// Optional origin of a synthetic user message (`"task"` for async task reports; omitted for human messages, `#93`).
    source: ?[]const u8 = null,
    /// Optional async task ID when `source == "task"` (`#93`).
    task_id: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    images: []const []const u8 = &.{},
    tool_calls: []const ToolCall = &.{},
    call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    exit_code: ?i32 = null,
    cwd: ?[]const u8 = null,
    model: ?[]const u8 = null,
    neutrino_ns: ?[]const u8 = null,
    /// Optional byte offset heard by the user on an interrupted assistant reply
    /// (persisted via append-only `.heard` nodes and applied during linearization).
    heard_bytes: ?usize = null,
    target_node_id: ?[]const u8 = null,
    stop_reason: ?StopReason = null,
    thinking_budget_hit: ?bool = null,
    loop_metrics: ?LoopMetrics = null,
    /// Optional step timing & classification metadata (`#50`; never serialized to LLM prompts).
    started_ms: ?i64 = null,
    duration_ms: ?u64 = null,
    thinking_ms: ?u64 = null,
    step: ?StepKind = null,
};

/// Named branch pointer stored inside `<id>.refs.json`.
pub const BranchRef = struct {
    name: []const u8,
    head: []const u8,
    neutrino_sid: ?u64 = null,
};

/// Default timeout (ms) for a frontend `client_tool` call when omitted.
pub const default_client_tool_timeout_ms: u32 = 30_000;

/// Frontend-registered tool definition persisted on a session (`POST /sessions`).
pub const ClientToolDef = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8 = "{\"type\":\"object\",\"properties\":{}}",
    /// Timeout in milliseconds (`0` disables timeout and waits until result, cancel, or SSE close).
    timeout_ms: u32 = default_client_tool_timeout_ms,
    /// Optional explicit timeline `StepKind` wire name (e.g. `"image"`, `"search"`, `#83`).
    step: ?[]const u8 = null,
};

/// Returns `true` for daemon-owned orchestration builtins that `client_tools` may never shadow.
pub fn isReservedOrchestrationTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "fork_distill") or
        std.mem.eql(u8, name, "delegate_async") or
        std.mem.eql(u8, name, "task_status") or
        std.mem.eql(u8, name, "message_task") or
        std.mem.eql(u8, name, "report_progress") or
        std.mem.eql(u8, name, "cancel_task");
}

/// Request body for `POST /sessions/:id/tool_result` (frontend tool callback).
pub const ToolResultRequest = struct {
    call_id: []const u8,
    output: []const u8 = "",
    images: []const []const u8 = &.{},
    exit_code: i32 = 0,
};

/// Mutable branch/head pointers stored atomically in `<id>.refs.json`.
pub const SessionRefs = struct {
    head: []const u8,
    pinned: []const u8,
    active_branch: []const u8 = "main",
    branches: []const BranchRef = &.{},
    next_seq: u32,
    cwd: []const u8,
    model: []const u8,
    neutrino_ns: []const u8,
    created_ts: i64,
    client_tools: []const ClientToolDef = &.{},
    /// Optional UI session metadata persisted inside `<sid>.refs.json(.enc)` (`#49`, `#96`).
    title: ?[]const u8 = null,
    title_source: ?[]const u8 = null,
    /// True once the automatic title has had its one-time post-turn-3 second look (`#96`).
    title_auto_refined: ?bool = null,
    project: ?[]const u8 = null,
    /// Origin of `project` (`"manual"` via PATCH, `"mode"` from mode default_project, or `null` for legacy refs, `#104`).
    project_source: ?[]const u8 = null,
    ui_pinned: ?bool = null,
    archived: ?bool = null,
    kind: ?[]const u8 = null,
    updated_ts: ?i64 = null,
    /// Optional named mode & per-model profile persisted in refs (`#52`).
    mode: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    /// One-shot flag indicating `cwd` changed via `PATCH /sessions/:id` and the next turn
    /// should inform the model via a model-only `note` (`#87`).
    cwd_notice_pending: ?bool = null,
};

/// Summary entry returned by `POST /sessions`, `PATCH /sessions/:id`, and `GET /sessions`.
pub const SessionSummary = struct {
    id: []const u8,
    cwd: []const u8,
    model: []const u8,
    head: []const u8,
    branch: []const u8 = "main",
    node_count: u32,
    created_ts: i64,
    updated_ts: i64 = 0,
    /// When `true`, session lives strictly in daemon RAM (`--private`) with zero disk persistence.
    private: bool = false,
    /// When `true`, session is stored AEAD-encrypted at rest (`#32`).
    encrypted: bool = false,
    title: ?[]const u8 = null,
    title_source: ?[]const u8 = null,
    project: ?[]const u8 = null,
    pinned: bool = false,
    archived: bool = false,
    kind: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    /// Optional note returned by `PATCH /sessions/:id` when switching mode mid-session (`#52`).
    mode_note: ?[]const u8 = null,
    /// Optional compact `[kind, ms]` strip (at most 24 entries) populated when `GET /sessions?timeline=1` (`#50`).
    timeline: ?[]const timeline.TimelinePoint = null,
};

/// Returns `true` when `session_id` identifies a RAM-only `--private` session (`p-...`).
pub fn isPrivateSessionId(session_id: []const u8) bool {
    return std.mem.startsWith(u8, session_id, "p-");
}

/// Response returned by `GET /sessions`.
pub const SessionsListResponse = struct {
    sessions: []const SessionSummary,
};

/// Response returned by `GET /sessions/:id`.
pub const SessionDetailResponse = struct {
    summary: SessionSummary,
    branches: []const BranchRef = &.{},
    nodes: []const SessionNode,
};

/// Request body for `POST /sessions`.
pub const CreateSessionRequest = struct {
    cwd: ?[]const u8 = null,
    system: ?[]const u8 = null,
    /// Optional voice/assistant persona system prompt alias (used when `system` is omitted).
    persona: ?[]const u8 = null,
    model: ?[]const u8 = null,
    /// When `true`, creates an ephemeral RAM-only session (no `.jsonl`, `.refs.json`, or audit logs).
    private: bool = false,
    /// When `true`, explicitly opts out of vault encryption and writes cleartext `.jsonl`/`.refs.json`.
    plain: bool = false,
    /// Optional list of Agent Skill names (`SKILL.md`) composed into the position-0 system prompt.
    skills: []const []const u8 = &.{},
    /// Optional frontend `client_tools` registered directly on the session (`#41`).
    client_tools: ?[]const ClientToolDef = null,
    /// Optional named mode ID (`#52`) applied at session creation (position-0 prompt + tools + skills).
    mode: ?[]const u8 = null,
    /// Optional per-model profile ID (`#52`) stored in session refs.
    profile: ?[]const u8 = null,
};

/// Public metadata for one discovered Agent Skill (`SKILL.md`).
pub const SkillSummary = struct {
    name: []const u8,
    description: []const u8,
    scope: []const u8,
    bytes: usize,
    path: []const u8,
};

/// Response body for `GET /skills`.
pub const SkillsListResponse = struct {
    skills: []const SkillSummary,
};

/// Response body for `GET /skills/:name`.
pub const SkillDetailResponse = struct {
    name: []const u8,
    description: []const u8,
    scope: []const u8,
    path: []const u8,
    body: []const u8,
};

/// Request body for `POST /sessions/:id/skills` (append-only mid-session activation, zero KV invalidation).
pub const InjectSkillRequest = struct {
    name: []const u8,
};

/// Response body for `POST /sessions/:id/skills`.
pub const InjectSkillResponse = struct {
    ok: bool = true,
    node_id: []const u8,
    name: []const u8,
};

/// Approval waiting policy for interactive elevation prompts (`#44`).
pub const ApprovalMode = enum {
    /// Wait indefinitely until answered or cancelled (no timeout deadline).
    wait,
    /// Wait up to `approval_timeout_ms` (default 120 s) before timing out.
    timeout,
    /// Refuse immediately without prompting (for unattended / non-interactive clients).
    deny,

    /// Parses `"wait"`, `"timeout"`, or `"deny"` (case-insensitive), returning `null` if unknown.
    pub fn parse(raw: []const u8) ?ApprovalMode {
        if (std.ascii.eqlIgnoreCase(raw, "wait")) return .wait;
        if (std.ascii.eqlIgnoreCase(raw, "timeout")) return .timeout;
        if (std.ascii.eqlIgnoreCase(raw, "deny")) return .deny;
        return null;
    }
};

/// Request body for `POST /sessions/:id/turns`.
pub const TurnRequest = struct {
    content: []const u8,
    /// Optional note for the model kept separate from user `content` (`#70`).
    note: ?[]const u8 = null,
    /// Optional UTF-8 byte ranges inside `content` produced by speech recognition (`#85`).
    dictated: ?[]const DictatedSpan = null,
    /// Optional source user node ID when retrying/editing a prior message so its `note`
    /// is inherited unless a new `note` is explicitly provided (`#70.6`).
    from_node_id: ?[]const u8 = null,
    images: []const []const u8 = &.{},
    branch: ?[]const u8 = null,
    tool_mode: ?[]const u8 = null,
    allowed_tools: ?[]const []const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    top_k: ?u32 = null,
    min_p: ?f32 = null,
    max_steps: ?u32 = null,
    max_tokens: ?u32 = null,
    /// Optional sliding window capping recent images serialized to the LLM (`null` = keep all).
    max_context_images: ?u32 = null,
    source: ?[]const u8 = null,
    task_id: ?[]const u8 = null,
    /// Interactive approval policy (`"wait"`, `"timeout"`, or `"deny"`; default `"timeout"` 120 s, `#44`).
    approvals: ?[]const u8 = null,
    /// Custom approval wait deadline in milliseconds when `approvals == "timeout"` (`#44`).
    approval_timeout_ms: ?u32 = null,
    /// When `true`, client disconnect detaches without cancelling the daemon-owned run (`#47`).
    detach: bool = false,
};

/// Request body for `POST /sessions/:id/fork`.
pub const ForkRequest = struct {
    name: ?[]const u8 = null,
};

/// Response body for `POST /sessions/:id/fork`.
pub const ForkResponse = struct {
    id: []const u8,
    branch: []const u8,
    head: []const u8,
};

/// Request body for `POST /sessions/:id/distill`.
pub const DistillRequest = struct {
    task: []const u8,
    images: []const []const u8 = &.{},
    allowed_tools: ?[]const []const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    top_k: ?u32 = null,
    min_p: ?f32 = null,
    max_steps: ?u32 = null,
    max_tokens: ?u32 = null,
};

/// Response body for `POST /sessions/:id/distill`.
pub const DistillResponse = struct {
    id: []const u8,
    head: []const u8,
    steps: u32,
    summary: []const u8,
};

/// Request body for `POST /sessions/:id/compact`.
pub const CompactRequest = struct {
    instructions: ?[]const u8 = null,
};

/// Response body for `POST /sessions/:id/compact`.
pub const CompactResponse = struct {
    id: []const u8,
    head: []const u8,
    old_namespace: []const u8,
    new_namespace: []const u8,
    evicted_cache: bool,
    summary: []const u8,
};

/// Request body for `POST /sessions/:id/rollback`.
pub const RollbackRequest = struct {
    node_id: []const u8,
};

/// Response body for `POST /sessions/:id/rollback`.
pub const RollbackResponse = struct {
    id: []const u8,
    head: []const u8,
};

/// Request body for `PATCH /sessions/:id/heard` (and optional body on `POST /sessions/:id/cancel`).
pub const HeardRequest = struct {
    heard_bytes: usize,
    node_id: ?[]const u8 = null,
    branch: ?[]const u8 = null,
};

/// Response body for `PATCH /sessions/:id/heard`.
pub const HeardResponse = struct {
    id: []const u8,
    node_id: []const u8,
    heard_bytes: usize,
    content_bytes: usize,
    truncated: bool,
};

/// Lifecycle state of an asynchronous background sub-agent task (`delegate_async`).
pub const TaskStatus = enum {
    running,
    done,
    failed,
    cancelled,
};

/// Live execution phase of a running agent or sub-agent (`IDLE`/`THINKING`/`GENERATING`/`TOOL CALL`).
pub const TaskPhase = enum {
    idle,
    thinking,
    generating,
    tool_call,

    /// Human-readable full uppercase phase badge.
    pub fn label(self: TaskPhase) []const u8 {
        return switch (self) {
            .idle => "IDLE",
            .thinking => "THINKING",
            .generating => "GENERATING",
            .tool_call => "TOOL CALL",
        };
    }

    /// Compact uppercase phase badge for narrow status bars.
    pub fn shortLabel(self: TaskPhase) []const u8 {
        return switch (self) {
            .idle => "IDLE",
            .thinking => "THINK",
            .generating => "GEN",
            .tool_call => "TOOL",
        };
    }
};

/// Request body for `POST /tasks/:id/message` (live steering of a running sub-agent).
pub const MessageTaskRequest = struct {
    message: []const u8,
};

/// Request body for `POST /sessions/:id/steer` (accepts `content` or legacy `message` plus optional `note` and `dictated`, `#70`, `#85`).
pub const SteerRequest = struct {
    content: ?[]const u8 = null,
    message: ?[]const u8 = null,
    note: ?[]const u8 = null,
    dictated: ?[]const DictatedSpan = null,
};

/// Snapshot describing a delegated background sub-agent task (including live progress).
pub const TaskInfo = struct {
    id: []const u8,
    session_id: []const u8,
    goal: []const u8,
    status: TaskStatus,
    phase: TaskPhase = .idle,
    reasoning_effort: []const u8,
    steps: u32 = 0,
    max_steps: u32 = 0,
    tool_calls_executed: u32 = 0,
    elapsed_s: i64 = 0,
    current_activity: ?[]const u8 = null,
    live_trace: ?[]const u8 = null,
    recent_actions: []const []const u8 = &.{},
    reports: []const []const u8 = &.{},
    pending_messages: u32 = 0,
    summary: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    created_ts: i64 = 0,
    finished_ts: ?i64 = null,
    /// Multi-agent hierarchy & structured timeline fields (`#50`).
    parent_id: ?[]const u8 = null,
    group_id: ?[]const u8 = null,
    depth: u8 = 1,
    name: ?[]const u8 = null,
    actions: []const timeline.TaskAction = &.{},
};

/// Response body for `GET /tasks`.
pub const TasksListResponse = struct {
    tasks: []const TaskInfo,
};

/// Response body for `DELETE /sessions/:id` and `POST /sessions/:id/cancel`.
pub const OkResponse = struct {
    ok: bool = true,
};

/// Request body for stateless ephemeral 1-shot `POST /complete` (e.g. blind critics,
/// classifiers, refiner prompts, layout extractors used by `tau-xxx` apps).
pub const CompleteRequest = struct {
    system: ?[]const u8 = null,
    prompt: []const u8,
    images: []const []const u8 = &.{},
    model: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    top_k: ?u32 = null,
    min_p: ?f32 = null,
    max_tokens: ?u32 = null,
    /// Optional raw JSON `response_format` (`json_schema` / `json_object`, `#54`).
    response_format_json: ?[]const u8 = null,
};

/// Response body for stateless ephemeral 1-shot `POST /complete`.
pub const CompleteResponse = struct {
    content: []const u8,
    reasoning: ?[]const u8 = null,
    prompt_tokens: u32 = 0,
    completion_tokens: u32 = 0,
};

/// Upstream live inference phase kept for backward compatibility with existing UIs (`#100`).
pub const LivePhase = progress_wire.LivePhase;

/// Live per-session progress snapshot streamed over SSE `.progress` and voice WebSocket (`#100`).
pub const LiveProgress = progress_wire.LiveProgress;

/// Builds a canonical `.progress` `TurnEvent` from `raw`, populating both `#100` stage fields
/// and legacy `phase`/`prefill_done`/`prefill_total` fields.
pub fn progressTurnEvent(raw: LiveProgress) TurnEvent {
    const p = raw.normalized();
    return .{
        .type = .progress,
        .stage = if (p.stage.len > 0) p.stage else null,
        .done = p.done,
        .total = p.total,
        .unit = if (p.unit.len > 0) p.unit else null,
        .cached = p.cached,
        .tps = p.tps,
        .stage_ms = p.stage_ms,
        .elapsed_ms = p.elapsed_ms,
        .detail = if (p.detail) |d| (if (d.len > 0) d else null) else null,
        .step = if (p.step) |st| .{ .num = st } else null,
        .task_id = p.task_id,
        .phase = p.phase.label(),
        .prefill_done = p.prefill_done,
        .prefill_total = p.prefill_total,
        .cached_tokens = @intCast(@min(p.cached_tokens, std.math.maxInt(u32))),
        .live_tps = p.live_tps,
    };
}

/// Tagged JSON event streamed over SSE on `POST /sessions/:id/turns` and `GET /sessions/:id/events`.
pub const TurnEvent = struct {
    type: EventKind,
    text: ?[]const u8 = null,
    call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
    output: ?[]const u8 = null,
    exit_code: ?i32 = null,
    head: ?[]const u8 = null,
    steps: ?u32 = null,
    prompt_tokens: ?u32 = null,
    completion_tokens: ?u32 = null,
    cached_tokens: ?u32 = null,
    phase: ?[]const u8 = null,
    prefill_done: ?u64 = null,
    prefill_total: ?u64 = null,
    done: ?u64 = null,
    total: ?u64 = null,
    unit: ?[]const u8 = null,
    cached: ?u64 = null,
    tps: ?f64 = null,
    stage_ms: ?u64 = null,
    detail: ?[]const u8 = null,
    elapsed_ms: ?u64 = null,
    live_tps: ?f64 = null,
    task_id: ?[]const u8 = null,
    status: ?[]const u8 = null,
    notify_parent: ?bool = null,
    message: ?[]const u8 = null,
    timeout_ms: ?u32 = null,
    approval_id: ?[]const u8 = null,
    cmd: ?[]const u8 = null,
    needs: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    judge_verdict: ?[]const u8 = null,
    decision: ?[]const u8 = null,
    decider: ?[]const u8 = null,
    stop_reason: ?StopReason = null,
    thinking_budget_hit: ?bool = null,
    loop_metrics: ?LoopMetrics = null,
    max_steps_reached: ?bool = null,
    /// Classified step kind (`tool_start`/`tool_end`, `#50`) or denoising step number (`image_step`, `#55`).
    step: ?timeline.StepValue = null,
    /// 0-based image index in a multi-image generation (`image_step`/`image_stage`, `#55`, `#66`).
    image: ?u32 = null,
    /// Total image count in a multi-image generation (`image_step`/`image_stage`, `#55`, `#66`).
    images: ?u32 = null,
    /// Live image pipeline stage (`"queued"|"waiting"|"encode"|"denoise"|"decode"`, `#66`).
    stage: ?[]const u8 = null,
    /// Optional denoising preview object matching Neutrino `#171` (`{mime,w,h,b64}`, `#66`).
    preview: ?timeline.ImagePreview = null,
    /// Sidecar session media reference (`"media:..."`, never raw bytes, on `image_done`, `#89`).
    media: ?[]const u8 = null,
    /// Pixel width of a finished picture (`image_done`, `#89`).
    w: ?u32 = null,
    /// Pixel height of a finished picture (`image_done`, `#89`).
    h: ?u32 = null,
    /// Seed used for a finished picture (`image_done`, `#89`).
    seed: ?i64 = null,
};

/// Discriminator for `TurnEvent` SSE payloads.
pub const EventKind = enum {
    reasoning,
    delta,
    progress,
    steer_applied,
    usage,
    tool_start,
    tool_call_request,
    approval_required,
    approval_resolved,
    tool_end,
    turn_done,
    task_progress,
    task_done,
    resync,
    image_plan,
    image_version,
    image_audit,
    image_kept,
    image_stage,
    image_step,
    image_done,
    @"error",
};

/// Kind of daemon-owned session run tracked by `RunRegistry` (`#47`).
pub const RunKind = enum {
    turn,
    loop,
    cron,
};

/// Lifecycle state of a daemon-owned session run (`#47`).
pub const RunStatus = enum {
    running,
    done,
    failed,
    cancelled,
};

/// Metadata snapshot returned by `GET /sessions/:id/run` (`#47`).
pub const RunInfo = struct {
    run_id: []const u8,
    session_id: []const u8,
    kind: RunKind,
    status: RunStatus,
    prompt: []const u8 = "",
    last_seq: u64 = 0,
    started_ts: i64 = 0,
    finished_ts: ?i64 = null,
    detach: bool = false,
    subscribers: u32 = 0,
    /// Optional origin when triggered by a completed async task (`"task"`, omitted for human turns, `#93`).
    source: ?[]const u8 = null,
    /// Optional async task ID when `source == "task"` (`#93`).
    task_id: ?[]const u8 = null,
};

/// Request body for `POST /sessions/:id/approve` (`#26`, `#44`).
pub const ApproveRequest = struct {
    approval_id: []const u8,
    /// `"allow_once"`, `"allow_session"`, `"allow_project"`, or `"deny"`.
    decision: []const u8,
    reason: ?[]const u8 = null,
};

/// One pending elevation approval returned by `GET /sessions/:id/approvals` (`#44`).
pub const PendingApprovalItem = struct {
    approval_id: []const u8,
    session_id: []const u8,
    cmd: []const u8,
    needs: []const u8,
    reason: []const u8 = "",
    judge_verdict: ?[]const u8 = null,
    age_ms: u64 = 0,
    timeout_ms: ?u32 = null,
    remaining_ms: ?u64 = null,
};

/// Response body for `GET /sessions/:id/approvals` (`#44`).
pub const ApprovalsListResponse = struct {
    approvals: []const PendingApprovalItem = &.{},
};

/// Request body for `POST /sessions/:id/permissions` (`#26`, `#40`).
pub const PermissionsUpdateRequest = struct {
    afk: ?bool = null,
    guard: ?[]const u8 = null,
    revoke: ?[]const u8 = null,
    grant: ?[]const u8 = null,
    grant_project: bool = false,
};

/// Residency state of one configured model preset on Neutrino Unified AI Daemon (`#27`).
pub const ModelStatus = enum {
    loaded,
    loading,
    unloaded,

    /// Returns short lowercase display label.
    pub fn label(self: ModelStatus) []const u8 {
        return @tagName(self);
    }

    /// Parses `"loaded"`, `"loading"`, or `"unloaded"` (defaults to `.unloaded`).
    pub fn parse(raw: []const u8) ModelStatus {
        if (std.mem.eql(u8, raw, "loaded")) return .loaded;
        if (std.mem.eql(u8, raw, "loading")) return .loading;
        return .unloaded;
    }
};

/// One configured LLM preset entry returned by `GET /models` (`#27`).
pub const ModelInfo = struct {
    id: []const u8,
    architecture: []const u8 = "",
    max_model_len: u64 = 0,
    vision: bool = false,
    status: ModelStatus = .unloaded,
    vram_mib: u64 = 0,
    description: []const u8 = "",
};

/// Response payload for `GET /models` (`#27`).
pub const ModelsListResponse = struct {
    active_model: []const u8 = "none",
    models: []const ModelInfo = &.{},
};

/// Request payload for `POST /models/load` (`#27`).
pub const ModelLoadRequest = struct {
    model: []const u8,
    session_id: ?[]const u8 = null,
    force: bool = false,
};

/// Request payload for `POST /models/unload` (`#27`).
pub const ModelUnloadRequest = struct {
    model: ?[]const u8 = null,
    force: bool = false,
};

/// Response payload for `POST /models/load` and `POST /models/unload` (`#27`).
pub const ModelActionResponse = struct {
    success: bool = true,
    model: []const u8 = "none",
    message: []const u8 = "",
};

/// Errors returned when parsing transport addresses.
pub const AddressError = error{
    InvalidAddress,
    InvalidPort,
};

/// Parses `"host:port"` or `"http://host:port"` into a `HostPort`.
pub fn parseHostPort(raw: []const u8) AddressError!HostPort {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, s, "http://")) {
        s = s["http://".len..];
    } else if (std.mem.startsWith(u8, s, "https://")) {
        s = s["https://".len..];
    }
    if (std.mem.findScalar(u8, s, '/')) |slash| {
        s = s[0..slash];
    }
    const colon = std.mem.findScalarLast(u8, s, ':') orelse return error.InvalidAddress;
    const host = s[0..colon];
    const port_str = s[colon + 1 ..];
    if (host.len == 0 or port_str.len == 0) return error.InvalidAddress;
    const port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidPort;
    if (port == 0) return error.InvalidPort;
    return .{ .host = host, .port = port };
}

/// Computes the default Unix socket path (`$XDG_RUNTIME_DIR/tau/taud.sock`,
/// falling back to `/tmp/tau-taud.sock`). Caller owns returned slice.
pub fn defaultSocketPath(gpa: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (environ_map.get("XDG_RUNTIME_DIR")) |runtime_dir| {
        if (runtime_dir.len > 0) {
            return gpa.print("{s}/tau/taud.sock", .{runtime_dir});
        }
    }
    return gpa.dupe(u8, "/tmp/tau-taud.sock");
}

/// Owned daemon `Endpoint` resolved from CLI flags and environment variables
/// (`--socket` / `TAU_SOCKET` -> Unix socket, `--host` / `TAU_HOST` -> TCP, else default socket).
pub const OwnedEndpoint = struct {
    endpoint: Endpoint,
    owned_path: ?[]u8 = null,

    /// Releases any allocated default socket path.
    pub fn deinit(self: *OwnedEndpoint, gpa: Allocator) void {
        if (self.owned_path) |p| gpa.free(p);
    }
};

/// Resolves a `tau daemon` endpoint for external `tau-xxx` client apps.
pub fn resolveDaemonEndpoint(
    gpa: Allocator,
    environ_map: *const std.process.Environ.Map,
    socket_opt: ?[]const u8,
    host_opt: ?[]const u8,
) (Allocator.Error || AddressError)!OwnedEndpoint {
    if (socket_opt) |s| return .{ .endpoint = .{ .unix = s } };
    if (host_opt orelse environ_map.get("TAU_HOST")) |raw_h| {
        if (raw_h.len > 0) {
            const hp = try parseHostPort(raw_h);
            return .{ .endpoint = .{ .tcp = hp } };
        }
    }
    if (environ_map.get("TAU_SOCKET")) |env_sock| {
        if (env_sock.len > 0) return .{ .endpoint = .{ .unix = env_sock } };
    }
    const sock = try defaultSocketPath(gpa, environ_map);
    return .{ .endpoint = .{ .unix = sock }, .owned_path = sock };
}

/// Computes the default session store directory (`$XDG_DATA_HOME/tau/sessions`
/// or `$HOME/.local/share/tau/sessions`, falling back to `/tmp/tau-sessions`).
pub fn defaultSessionsDir(gpa: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (environ_map.get("XDG_DATA_HOME")) |data_home| {
        if (data_home.len > 0) {
            return gpa.print("{s}/tau/sessions", .{data_home});
        }
    }
    if (environ_map.get("HOME")) |home| {
        if (home.len > 0) {
            return gpa.print("{s}/.local/share/tau/sessions", .{home});
        }
    }
    return gpa.dupe(u8, "/tmp/tau-sessions");
}

/// Computes the default global user config directory (`$XDG_CONFIG_HOME/tau` or `$HOME/.config/tau`).
pub fn defaultConfigDir(gpa: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (environ_map.get("XDG_CONFIG_HOME")) |cfg_home| {
        if (cfg_home.len > 0) {
            return gpa.print("{s}/tau", .{cfg_home});
        }
    }
    if (environ_map.get("HOME")) |home| {
        if (home.len > 0) {
            return gpa.print("{s}/.config/tau", .{home});
        }
    }
    return gpa.dupe(u8, "/tmp/tau-config");
}

/// Percent-encodes a query parameter value (RFC 3986 unreserved characters kept raw).
pub fn urlEncode(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len);
    const hex = "0123456789ABCDEF";
    for (raw) |c| {
        const unreserved = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.' or c == '~' or c == '/';
        if (unreserved) {
            try out.append(gpa, c);
        } else {
            try out.append(gpa, '%');
            try out.append(gpa, hex[c >> 4]);
            try out.append(gpa, hex[c & 0x0f]);
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Clamps `byte_offset` down to the nearest valid UTF-8 codepoint boundary `<= text.len`.
pub fn clampUtf8Boundary(text: []const u8, byte_offset: usize) usize {
    if (byte_offset >= text.len) return text.len;
    var i = byte_offset;
    while (i > 0 and (text[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

/// Decodes a percent-encoded query parameter value.
pub fn urlDecode(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch null;
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch null;
            if (hi != null and lo != null) {
                try out.append(gpa, (@as(u8, hi.?) << 4) | @as(u8, lo.?));
                i += 3;
                continue;
            }
        } else if (raw[i] == '+') {
            try out.append(gpa, ' ');
            i += 1;
            continue;
        }
        try out.append(gpa, raw[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// Appends `s` as a valid RFC 8259 JSON string literal (including quotes).
pub fn appendJsonString(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x08 => try out.appendSlice(gpa, "\\b"),
            0x0c => try out.appendSlice(gpa, "\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => try out.print(gpa, "\\u{x:0>4}", .{c}),
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
}

test {
    _ = @import("root_test.zig");
    _ = logging;
    _ = wire;
    _ = fmt;
    _ = png_meta;
    _ = png;
    _ = stop;
    _ = autonomy;
    _ = prompts;
    _ = desktop;
    _ = modes;
    _ = dictated;
    _ = notify;
    _ = vault;
}
