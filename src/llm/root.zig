//! HTTP/SSE client for `neutrino-serve` (with OpenAI fallback) and deterministic
//! `MockClient` for unit-testing `core/` without GPU or network.

const std = @import("std");
const protocol = @import("protocol");
const wire = protocol.wire;
/// OpenAI/neutrino SSE line parser and chunk accumulator.
pub const sse = @import("sse.zig");
/// Lock-free `GET /v1/metrics` live prefill poller & best-effort `POST /v1/cancel`.
pub const live_metrics = @import("live_metrics.zig");
/// Upstream `/v1/capabilities` and `/v1/images/*` HTTP helpers (`tau#12`).
pub const image_api = @import("image_api.zig");
/// OpenAI + neutrino chat request JSON encoder.
pub const encode = @import("encode.zig");
/// Control, telemetry, VRAM budget, and audio proxy helpers.
pub const proxy = @import("proxy.zig");
/// Neutrino Unified AI Daemon model catalog and hot-swap lifecycle helpers (`#27`).
pub const models = @import("models.zig");
/// Strict schema-aware recovery and sanitization of malformed LLM tool calls (`#129`).
pub const tool_repair = @import("tool_repair.zig");

const log = std.log.scoped(.llm);
const Allocator = std.mem.Allocator;

/// Re-exported streaming callback type.
pub const DeltaSink = sse.DeltaSink;
/// Re-exported completed assistant message type.
pub const CompletionResult = sse.CompletionResult;
/// Encodes `ChatRequest` as an OpenAI + neutrino JSON body.
pub const encodeChatRequestBody = encode.encodeChatRequestBody;

/// Capabilities discovered from the upstream inference server (`GET /v1/capabilities`).
pub const Capabilities = struct {
    neutrino_native: bool = false,
    sessions: bool = false,
    vision: bool = false,
    elastic_vram: bool = false,
    max_slots: u32 = 1,
    max_ctx: u32 = 0,
    vram_ceiling_mib: u64 = 0,
    cancel_by_request_id: bool = false,
    judge: bool = false,
    latent_steps: bool = false,
    json_schema: bool = false,
    vqa_score: bool = false,
    vqa_score_batch: bool = false,
    vision_file_urls: bool = false,
    vision_media_refs: bool = false,
    rag_embeddings: bool = false,
    rag_rerank: bool = false,
    guard_prompt_injection: bool = false,
    image_enabled: bool = false,
    kv_encryption: bool = false,
    no_disk_cache: bool = false,
};

/// Parses a `GET /v1/capabilities` JSON payload into a typed `Capabilities` struct.
pub const parseCapabilities = image_api.parseCapabilities;

/// One tool schema passed to `/v1/chat/completions`.
pub const ToolSchema = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
};

/// Default maximum output tokens requested per LLM step (`32k`, paired with Neutrino `#156` loop detection).
pub const default_max_tokens: u32 = 32768;

/// Chat completion request submitted by `core.AgentLoop`.
pub const ChatRequest = struct {
    model: []const u8,
    nodes: []const protocol.SessionNode,
    tools: []const ToolSchema = &.{},
    tool_mode: ?[]const u8 = null,
    allowed_tools: ?[]const []const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    thinking_budget_tokens: ?u32 = null,
    /// Enable Neutrino `#156` hybrid n-gram + logit-entropy repetition loop detector (`null` = omit).
    loop_detection: ?bool = true,
    include_entropy: bool = false,
    /// Opt-in training-free LaTER latent exploration steps (`neutrino#99`).
    latent_steps: ?u32 = null,
    /// Optional latent exploration temperature.
    latent_temp: ?f32 = null,
    /// Optional persistent CoW session id from `POST /v1/sessions/:id/fork`.
    session_id: ?u64 = null,
    /// Optional raw JSON for OpenAI `response_format` (`json_schema` | `json_object`, `neutrino#143`).
    response_format_json: ?[]const u8 = null,
    /// Optional client request identifier sent as `X-Request-Id` for targeted cancel (`neutrino#141`).
    request_id: ?[]const u8 = null,
    cache_namespace: ?[]const u8 = null,
    cache_policy: ?[]const u8 = null,
    /// When `true`, instructs Neutrino `#160` to never write L3 NVMe disk cache (`--private` sessions).
    no_disk_cache: bool = false,
    /// Optional opaque L3 KV encryption key identifier (`"vault:<hex8>"` / `"sess:<hex8>"`, `#160`).
    kv_key_id: ?[]const u8 = null,
    /// When `true`, Neutrino returns `423 Locked` instead of RAM-only fallback when `kv_key_id` is missing.
    kv_key_strict: bool = false,
    /// Optional explicit sampling overrides (`null` = omit so Neutrino preset sampling applies, `#33`, `#52`).
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    top_k: ?u32 = null,
    min_p: ?f32 = null,
    max_tokens: u32 = default_max_tokens,
    max_context_images: ?u32 = null,
};

/// Errors returned by an LLM client implementation.
pub const Error = error{
    OutOfMemory,
    InvalidUrl,
    ConnectionFailed,
    HttpError,
    ModelUnloaded,
    ModelBusy,
    ModelNotFound,
    InsufficientVram,
    Cancelled,
    IoFailed,
    NoMockReply,
};

/// Generic vtable interface implemented by `HttpClient` and `MockClient`.
pub const Client = struct {
    ctx: *anyopaque,
    completeStreamFn: *const fn (
        ctx: *anyopaque,
        gpa: Allocator,
        req: ChatRequest,
        sink: ?DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!CompletionResult,
    evictNamespaceFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, namespace: []const u8) bool = null,
    checkCacheNamespaceFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, namespace: []const u8) ?bool = null,
    setVramFreeMibFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, free_mib: ?u64, auto_vram: bool) bool = null,
    fetchCapabilitiesFn: ?*const fn (ctx: *anyopaque, gpa: Allocator) ?[]u8 = null,
    postImageFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, is_edit: bool, json_body: []const u8) Error![]u8 = null,
    postVisionScoreFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, json_body: []const u8) Error![]u8 = null,
    cancelUpstreamFn: ?*const fn (ctx: *anyopaque) bool = null,
    cancelRequestFn: ?*const fn (ctx: *anyopaque, request_id: ?[]const u8) bool = null,
    forkSessionFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, session_id: u64) Error!u64 = null,
    mergeSessionsFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, session_ids: []const u64, separator: ?[]const u8) Error!u64 = null,
    postVramWorkflowsFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, json_body: []const u8) Error![]u8 = null,
    postJudgeFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, json_body: []const u8) Error![]u8 = null,
    listModelsFn: ?*const fn (ctx: *anyopaque, gpa: Allocator) Error!models.OwnedModelList = null,
    fetchModelsRawFn: ?*const fn (ctx: *anyopaque, gpa: Allocator) Error![]u8 = null,
    loadModelFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, model_id: []const u8) Error!void = null,
    unloadModelFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, model_opt: ?[]const u8, force: bool) Error!void = null,
    ensureMediaFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, sha256_hex: []const u8, raw_bytes: []const u8) bool = null,
    deleteMediaFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, sha256_hex: []const u8) bool = null,
    pushKvKeyFn: ?*const fn (ctx: *anyopaque, key_b64: []const u8, key_id: []const u8) bool = null,
    deleteKvKeyFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, key_id_opt: ?[]const u8) bool = null,

    /// Executes a streaming chat completion.
    pub fn completeStream(
        self: Client,
        gpa: Allocator,
        req: ChatRequest,
        sink: ?DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!CompletionResult {
        return self.completeStreamFn(self.ctx, gpa, req, sink, cancel_flag);
    }

    /// Best-effort cache namespace purge (`DELETE /v1/cache/namespace/:ns`).
    pub fn evictNamespace(self: Client, gpa: Allocator, namespace: []const u8) bool {
        if (self.evictNamespaceFn) |f| return f(self.ctx, gpa, namespace);
        return false;
    }

    /// Probes whether `namespace` is still resident in Neutrino's cache (`#125`).
    /// Returns `true` if resident, `false` if evicted/absent/restarted, `null` if unsupported.
    pub fn checkCacheNamespace(self: Client, gpa: Allocator, namespace: []const u8) ?bool {
        if (self.checkCacheNamespaceFn) |f| return f(self.ctx, gpa, namespace);
        return null;
    }

    /// Best-effort Neutrino media purge (`DELETE /v1/media/:sha256`, `#91`).
    pub fn deleteMedia(self: Client, gpa: Allocator, sha256_hex: []const u8) bool {
        if (self.deleteMediaFn) |f| return f(self.ctx, gpa, sha256_hex);
        return false;
    }

    /// Best-effort elastic VRAM budget handoff (`POST /v1/vram/budget`).
    pub fn setVramFreeMib(self: Client, gpa: Allocator, free_mib: ?u64, auto_vram: bool) bool {
        if (self.setVramFreeMibFn) |f| return f(self.ctx, gpa, free_mib, auto_vram);
        return false;
    }

    /// Best-effort upstream capability discovery (`GET /v1/capabilities`).
    pub fn fetchCapabilities(self: Client, gpa: Allocator) ?[]u8 {
        if (self.fetchCapabilitiesFn) |f| return f(self.ctx, gpa);
        return null;
    }

    /// Submits a JSON request to `/v1/images/generations` or `/v1/images/edits`.
    pub fn postImage(self: Client, gpa: Allocator, is_edit: bool, json_body: []const u8) Error![]u8 {
        if (self.postImageFn) |f| return f(self.ctx, gpa, is_edit, json_body);
        return error.HttpError;
    }

    /// Submits a 1-pass `VQAScore` request to `/v1/vision/score` (`neutrino#113`).
    pub fn postVisionScore(self: Client, gpa: Allocator, json_body: []const u8) Error![]u8 {
        if (self.postVisionScoreFn) |f| return f(self.ctx, gpa, json_body);
        return error.HttpError;
    }

    /// Best-effort upstream cancel (`POST /v1/cancel`, `<= 500 ms` timeout) to abort a long prefill.
    pub fn cancelUpstream(self: Client) bool {
        if (self.cancelUpstreamFn) |f| return f(self.ctx);
        return false;
    }

    /// Best-effort targeted cancel (`POST /v1/cancel {"request_id":"..."}`, `neutrino#141`).
    pub fn cancelRequest(self: Client, request_id: ?[]const u8) bool {
        if (self.cancelRequestFn) |f| return f(self.ctx, request_id);
        if (request_id == null) return self.cancelUpstream();
        return false;
    }

    /// Forks a persistent CoW KV session (`POST /v1/sessions/:id/fork`).
    pub fn forkSession(self: Client, gpa: Allocator, session_id: u64) Error!u64 {
        if (self.forkSessionFn) |f| return f(self.ctx, gpa, session_id);
        return error.HttpError;
    }

    /// Merges multiple CoW KV sessions (`POST /v1/sessions/merge`).
    pub fn mergeSessions(self: Client, gpa: Allocator, session_ids: []const u64, separator: ?[]const u8) Error!u64 {
        if (self.mergeSessionsFn) |f| return f(self.ctx, gpa, session_ids, separator);
        return error.HttpError;
    }

    /// Declares predictive VRAM transition rules/presets (`POST /v1/vram/workflows`).
    pub fn postVramWorkflows(self: Client, gpa: Allocator, json_body: []const u8) Error![]u8 {
        if (self.postVramWorkflowsFn) |f| return f(self.ctx, gpa, json_body);
        return error.HttpError;
    }

    /// Invokes stateless 1-pass calibrated decision judge (`POST /v1/judge`, `neutrino#141`).
    pub fn postJudge(self: Client, gpa: Allocator, json_body: []const u8) Error![]u8 {
        if (self.postJudgeFn) |f| return f(self.ctx, gpa, json_body);
        return error.HttpError;
    }

    /// Lists configured model presets (`GET /v1/models`, zero autoload, `#27`).
    pub fn listModels(self: Client, gpa: Allocator) Error!models.OwnedModelList {
        if (self.listModelsFn) |f| return f(self.ctx, gpa);
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    /// Fetches the raw JSON payload of `GET /v1/models` with a 2 s timeout (`#57.1`).
    pub fn fetchModelsRaw(self: Client, gpa: Allocator) Error![]u8 {
        if (self.fetchModelsRawFn) |f| return f(self.ctx, gpa);
        return error.ConnectionFailed;
    }

    /// Hot-swaps the active LLM preset (`POST /v1/models/load`, `#27`).
    pub fn loadModel(self: Client, gpa: Allocator, model_id: []const u8) Error!void {
        if (self.loadModelFn) |f| return f(self.ctx, gpa, model_id);
        return error.HttpError;
    }

    /// Unloads the active LLM to reclaim VRAM (`POST /v1/models/unload`, `#27`).
    pub fn unloadModel(self: Client, gpa: Allocator, model_opt: ?[]const u8, force: bool) Error!void {
        if (self.unloadModelFn) |f| return f(self.ctx, gpa, model_opt, force);
        return error.HttpError;
    }

    /// Ensures raw media bytes for `sha256_hex` exist in Neutrino's `/v1/media` store (`#159`).
    pub fn ensureMedia(self: Client, gpa: Allocator, sha256_hex: []const u8, raw_bytes: []const u8) bool {
        if (self.ensureMediaFn) |f| return f(self.ctx, gpa, sha256_hex, raw_bytes);
        return false;
    }

    /// Best-effort L3 KV key registration (`POST /v1/cache/key`, `neutrino #160`).
    pub fn pushKvKey(self: Client, key_b64: []const u8, key_id: []const u8) bool {
        if (self.pushKvKeyFn) |f| return f(self.ctx, key_b64, key_id);
        return false;
    }

    /// Best-effort L3 KV key lock & zeroization (`DELETE /v1/cache/key`, `neutrino #160`).
    pub fn deleteKvKey(self: Client, gpa: Allocator, key_id_opt: ?[]const u8) bool {
        if (self.deleteKvKeyFn) |f| return f(self.ctx, gpa, key_id_opt);
        return false;
    }
};

/// Streaming HTTP/1.1 + SSE client targeting `neutrino-serve` (or any OpenAI server).
pub const HttpClient = struct {
    io: std.Io,
    base_url: []const u8,

    /// Callback invoked for each raw audio chunk streamed by `proxyAudioSpeechStream`.
    pub const AudioChunkCallback = proxy.AudioChunkCallback;

    /// Creates an HTTP client targeting `base_url` (e.g. `"http://127.0.0.1:13703"`).
    pub fn init(io: std.Io, base_url: []const u8) HttpClient {
        return .{ .io = io, .base_url = base_url };
    }

    /// Returns the generic `Client` handle backed by this `HttpClient`.
    pub fn client(self: *HttpClient) Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeStreamErased,
            .evictNamespaceFn = evictNamespaceErased,
            .checkCacheNamespaceFn = checkCacheNamespaceErased,
            .setVramFreeMibFn = setVramFreeMibErased,
            .fetchCapabilitiesFn = fetchCapabilitiesErased,
            .postImageFn = postImageErased,
            .postVisionScoreFn = postVisionScoreErased,
            .cancelUpstreamFn = cancelUpstreamErased,
            .cancelRequestFn = cancelRequestErased,
            .forkSessionFn = forkSessionErased,
            .mergeSessionsFn = mergeSessionsErased,
            .postVramWorkflowsFn = postVramWorkflowsErased,
            .postJudgeFn = postJudgeErased,
            .listModelsFn = listModelsErased,
            .fetchModelsRawFn = fetchModelsRawErased,
            .loadModelFn = loadModelErased,
            .unloadModelFn = unloadModelErased,
            .ensureMediaFn = ensureMediaErased,
            .deleteMediaFn = deleteMediaErased,
            .pushKvKeyFn = pushKvKeyErased,
            .deleteKvKeyFn = deleteKvKeyErased,
        };
    }

    fn pushKvKeyErased(ctx: *anyopaque, key_b64: []const u8, key_id: []const u8) bool {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return proxy.pushKvKey(self.io, self.base_url, key_b64, key_id);
    }

    fn deleteKvKeyErased(ctx: *anyopaque, gpa: Allocator, key_id_opt: ?[]const u8) bool {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return proxy.deleteKvKey(self.io, self.base_url, gpa, key_id_opt);
    }

    fn ensureMediaErased(ctx: *anyopaque, gpa: Allocator, sha256_hex: []const u8, raw_bytes: []const u8) bool {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return image_api.ensureMediaUploaded(self.io, self.base_url, gpa, sha256_hex, raw_bytes);
    }

    fn deleteMediaErased(ctx: *anyopaque, _: Allocator, sha256_hex: []const u8) bool {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return image_api.deleteMedia(self.io, self.base_url, sha256_hex);
    }

    fn cancelUpstreamErased(ctx: *anyopaque) bool {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return live_metrics.postCancelBestEffort(self.io, self.base_url, 500);
    }

    fn cancelRequestErased(ctx: *anyopaque, request_id: ?[]const u8) bool {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return live_metrics.postCancelRequestBestEffort(self.io, self.base_url, request_id, 500);
    }

    fn forkSessionErased(ctx: *anyopaque, gpa: Allocator, session_id: u64) Error!u64 {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return image_api.forkSession(self.io, self.base_url, gpa, session_id);
    }

    fn mergeSessionsErased(ctx: *anyopaque, gpa: Allocator, session_ids: []const u64, separator: ?[]const u8) Error!u64 {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return image_api.mergeSessions(self.io, self.base_url, gpa, session_ids, separator);
    }

    fn postVramWorkflowsErased(ctx: *anyopaque, gpa: Allocator, json_body: []const u8) Error![]u8 {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return image_api.postVramWorkflowsJson(self.io, self.base_url, gpa, json_body);
    }

    fn postJudgeErased(ctx: *anyopaque, gpa: Allocator, json_body: []const u8) Error![]u8 {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return image_api.postJudgeJson(self.io, self.base_url, gpa, json_body);
    }

    fn listModelsErased(ctx: *anyopaque, gpa: Allocator) Error!models.OwnedModelList {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return models.listModels(self.io, self.base_url, gpa);
    }

    fn fetchModelsRawErased(ctx: *anyopaque, gpa: Allocator) Error![]u8 {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return models.fetchModelsRaw(self.io, self.base_url, gpa, 2000);
    }

    fn loadModelErased(ctx: *anyopaque, gpa: Allocator, model_id: []const u8) Error!void {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return models.loadModel(self.io, self.base_url, gpa, model_id);
    }

    fn unloadModelErased(ctx: *anyopaque, gpa: Allocator, model_opt: ?[]const u8, force: bool) Error!void {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return models.unloadModel(self.io, self.base_url, gpa, model_opt, force);
    }

    fn postVisionScoreErased(ctx: *anyopaque, gpa: Allocator, json_body: []const u8) Error![]u8 {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return image_api.postVisionScoreJson(self.io, self.base_url, gpa, json_body);
    }

    fn fetchCapabilitiesErased(ctx: *anyopaque, gpa: Allocator) ?[]u8 {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return image_api.proxyCapabilities(self.io, self.base_url, gpa) catch null;
    }

    fn postImageErased(ctx: *anyopaque, gpa: Allocator, is_edit: bool, json_body: []const u8) Error![]u8 {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return image_api.postImageJson(self.io, self.base_url, gpa, is_edit, json_body);
    }

    fn completeStreamErased(
        ctx: *anyopaque,
        gpa: Allocator,
        req: ChatRequest,
        sink: ?DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!CompletionResult {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return self.completeStream(gpa, req, sink, cancel_flag);
    }

    fn evictNamespaceErased(ctx: *anyopaque, gpa: Allocator, namespace: []const u8) bool {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return self.evictNamespace(gpa, namespace);
    }

    fn checkCacheNamespaceErased(ctx: *anyopaque, gpa: Allocator, namespace: []const u8) ?bool {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return proxy.checkCacheNamespace(self.io, self.base_url, gpa, namespace);
    }

    fn setVramFreeMibErased(ctx: *anyopaque, gpa: Allocator, free_mib: ?u64, auto_vram: bool) bool {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return self.setVramFreeMib(gpa, free_mib, auto_vram);
    }

    /// Proxies `GET /v1/capabilities` to `neutrino-serve` and returns the raw JSON body.
    pub fn proxyCapabilities(self: *HttpClient, gpa: Allocator) Error![]u8 {
        return image_api.proxyCapabilities(self.io, self.base_url, gpa);
    }

    /// Calls `DELETE /v1/cache/namespace/<namespace>` on `neutrino-serve`.
    pub fn evictNamespace(self: *HttpClient, gpa: Allocator, namespace: []const u8) bool {
        return proxy.evictNamespace(self.io, self.base_url, gpa, namespace);
    }

    /// Calls `POST /v1/vram/budget` on `neutrino-serve` for GPU tool VRAM handoff.
    pub fn setVramFreeMib(self: *HttpClient, gpa: Allocator, free_mib: ?u64, auto_vram: bool) bool {
        _ = gpa;
        return proxy.setVramFreeMib(self.io, self.base_url, free_mib, auto_vram);
    }

    /// Proxies `GET /v1/vram/budget` or `POST /v1/vram/budget` to `neutrino-serve`.
    pub fn proxyVramBudget(self: *HttpClient, gpa: Allocator, post_body: ?[]const u8) Error![]u8 {
        return proxy.proxyVramBudget(self.io, self.base_url, gpa, post_body);
    }

    /// Thin JSON pass-through proxy preserving upstream status and error bodies (`#45`).
    pub fn proxyJsonEndpoint(
        self: *HttpClient,
        gpa: Allocator,
        method: []const u8,
        path: []const u8,
        post_body: ?[]const u8,
        max_bytes: usize,
    ) Error!proxy.RawProxyResponse {
        return proxy.proxyJsonEndpoint(self.io, self.base_url, gpa, method, path, post_body, max_bytes);
    }

    /// Fetches `GET /health` from upstream `neutrino-serve` and returns the raw JSON body.
    pub fn proxyHealth(self: *HttpClient, gpa: Allocator) Error![]u8 {
        return proxy.proxyHealth(self.io, self.base_url, gpa);
    }

    /// Proxies `POST /v1/audio/transcriptions` to `neutrino-serve`.
    pub fn proxyAudioTranscriptions(
        self: *HttpClient,
        gpa: Allocator,
        body: []const u8,
        content_type: []const u8,
        query: []const u8,
    ) Error![]u8 {
        return proxy.proxyAudioPost(self.io, self.base_url, gpa, "/v1/audio/transcriptions", query, body, content_type);
    }

    /// Proxies `POST /v1/audio/decide` to `neutrino-serve`.
    pub fn proxyAudioDecide(
        self: *HttpClient,
        gpa: Allocator,
        body: []const u8,
        content_type: []const u8,
        query: []const u8,
    ) Error![]u8 {
        return proxy.proxyAudioPost(self.io, self.base_url, gpa, "/v1/audio/decide", query, body, content_type);
    }

    /// Proxies `POST /v1/audio/speech` to `neutrino-serve`, streaming raw audio chunks live.
    pub fn proxyAudioSpeechStream(self: *HttpClient, json_body: []const u8, cb: AudioChunkCallback) Error!void {
        return proxy.proxyAudioSpeechStream(self.io, self.base_url, json_body, cb);
    }

    /// Best-effort pre-warm proxy for `POST /v1/audio/warm` (`#79`).
    pub fn proxyAudioWarm(self: *HttpClient, json_body: []const u8) bool {
        return proxy.proxyAudioWarm(self.io, self.base_url, json_body);
    }

    /// Streams `POST /v1/chat/completions` and accumulates the full assistant turn.
    pub fn completeStream(
        self: *HttpClient,
        gpa: Allocator,
        req: ChatRequest,
        sink: ?DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!CompletionResult {
        if (cancel_flag.load(.acquire)) return error.Cancelled;

        const hp = protocol.parseHostPort(self.base_url) catch return error.InvalidUrl;
        const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
        const stream = addr.connect(self.io, .{ .mode = .stream }) catch return error.ConnectionFailed;
        defer stream.close(self.io);

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        try encodeChatRequestBody(gpa, &body, req);

        var wbuf: [4096]u8 = undefined;
        var sw = stream.writer(self.io, &wbuf);
        var hdr_buf: [640]u8 = undefined;
        const hdr = if (req.request_id) |rid|
            std.mem.print(
                &hdr_buf,
                "POST /v1/chat/completions HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nX-Request-Id: {s}\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n",
                .{ hp.host, hp.port, body.items.len, rid },
            ) catch return error.IoFailed
        else
            std.mem.print(
                &hdr_buf,
                "POST /v1/chat/completions HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n",
                .{ hp.host, hp.port, body.items.len },
            ) catch return error.IoFailed;
        sw.interface.writeAll(hdr) catch return error.IoFailed;
        sw.interface.writeAll(body.items) catch return error.IoFailed;
        sw.interface.flush() catch return error.IoFailed;

        // Spawn lightweight per-request cancel watchdog (no `/v1/metrics` polling, `#100`).
        var watchdog: live_metrics.CancelWatchdog = .{
            .io = self.io,
            .base_url = self.base_url,
            .stream_fd = stream.socket.handle,
            .request_id = req.request_id,
            .cancel_flag = cancel_flag,
        };
        watchdog.start();
        defer watchdog.stopAndJoin();

        var rbuf: [8192]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);

        // Read HTTP status line and response headers.
        const status_line = wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return if (cancel_flag.load(.acquire)) error.Cancelled else error.IoFailed,
        };
        defer gpa.free(status_line);
        const status = wire.parseHttpStatus(status_line) orelse return error.HttpError;

        var is_chunked = false;
        var kv_key_missing = false;
        while (true) {
            const hline = wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return if (cancel_flag.load(.acquire)) error.Cancelled else error.IoFailed,
            };
            defer gpa.free(hline);
            if (hline.len == 0) break;
            if (wire.isChunkedHeaderLine(hline)) is_chunked = true;
            if (std.ascii.startsWithIgnoreCase(hline, "x-neutrino-kv-key-status:")) {
                const val = std.mem.trim(u8, hline["x-neutrino-kv-key-status:".len..], " \t");
                if (std.ascii.eqlIgnoreCase(val, "missing")) kv_key_missing = true;
            }
        }
        if (status < 200 or status >= 300) {
            const snippet = sr.interface.allocRemaining(gpa, .limited(512)) catch null;
            defer if (snippet) |s| gpa.free(s);
            const trimmed = if (snippet) |s| std.mem.trim(u8, s, " \t\r\n") else "";
            if (trimmed.len > 0) {
                log.warn("upstream LLM HTTP {d}: {s}", .{ status, trimmed });
            } else {
                log.warn("upstream LLM HTTP {d}", .{status});
            }
            if (status == 507 or
                std.mem.find(u8, trimmed, "vram_too_small") != null or
                std.mem.find(u8, trimmed, "VramLimitExceeded") != null)
            {
                return error.InsufficientVram;
            }
            if (status == 503) return error.ModelUnloaded;
            if (status == 409) return error.ModelBusy;
            if (status == 404) return error.ModelNotFound;
            return error.HttpError;
        }

        var acc = sse.StreamAccumulator.init(gpa);
        defer acc.deinit();

        if (is_chunked) {
            readChunkedSse(gpa, &sr.interface, &acc, sink, cancel_flag) catch |err| {
                return if (cancel_flag.load(.acquire)) error.Cancelled else err;
            };
        } else {
            while (!cancel_flag.load(.acquire)) {
                const line = wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
                    error.EndOfStream => break,
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return if (cancel_flag.load(.acquire)) error.Cancelled else error.IoFailed,
                };
                defer gpa.free(line);
                if (try acc.feedLine(line, sink)) break;
            }
        }
        if (cancel_flag.load(.acquire)) return error.Cancelled;
        var out = try acc.finish();
        out.kv_key_missing = kv_key_missing;
        return out;
    }
};

fn readChunkedSse(
    gpa: Allocator,
    reader: *std.Io.Reader,
    acc: *sse.StreamAccumulator,
    sink: ?DeltaSink,
    cancel_flag: *const std.atomic.Value(bool),
) Error!void {
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);

    while (!cancel_flag.load(.acquire)) {
        const size_line = wire.readLineAlloc(gpa, reader) catch |err| switch (err) {
            error.EndOfStream => break,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(size_line);
        const chunk_len = switch (wire.parseChunkSizeLine(size_line)) {
            .empty => continue,
            .invalid => return error.IoFailed,
            .size => |n| n,
        };
        if (chunk_len == 0) break;

        var rem = chunk_len;
        var tmp: [4096]u8 = undefined;
        while (rem > 0) {
            const want = @min(rem, tmp.len);
            reader.readSliceAll(tmp[0..want]) catch return error.IoFailed;
            rem -= want;
            var start: usize = 0;
            for (tmp[0..want], 0..) |b, idx| {
                if (b == '\n') {
                    try line_buf.appendSlice(gpa, tmp[start..idx]);
                    const done = try acc.feedLine(line_buf.items, sink);
                    line_buf.clearRetainingCapacity();
                    if (done) return;
                    start = idx + 1;
                }
            }
            if (start < want) {
                try line_buf.appendSlice(gpa, tmp[start..want]);
            }
        }
        var crlf: [2]u8 = undefined;
        reader.readSliceAll(&crlf) catch return error.IoFailed;
    }
    if (line_buf.items.len > 0) {
        _ = try acc.feedLine(line_buf.items, sink);
    }
}

/// Deterministic mock LLM client and test callback client helpers.
pub const mock = @import("mock.zig");
/// Scripted reply returned by `MockClient` in unit tests.
pub const MockReply = mock.MockReply;
/// Deterministic thread-safe in-memory LLM stub for testing `core.AgentLoop` and async tasks.
pub const MockClient = mock.MockClient;

/// Public wrapper around `proxy.readHttpBodyAlloc` for sibling `image_api.zig`.
pub fn readHttpBodyAllocPublic(gpa: Allocator, reader: *std.Io.Reader, max_bytes: usize) Error![]u8 {
    return proxy.readHttpBodyAlloc(gpa, reader, max_bytes);
}

test {
    _ = sse;
    _ = live_metrics;
    _ = image_api;
    _ = encode;
    _ = models;
    _ = tool_repair;
    _ = @import("qa_test.zig");
}
