//! HTTP `voice.Backend` adapter for `tau-assistant` talking exclusively to
//! `tau daemon` (`#76`).

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const voice_mod = @import("voice");
const screen = @import("devices").screen;
const app_mod = @import("root.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;
const VoiceApp = app_mod.VoiceApp;

const MoodJson = struct {
    label: []const u8 = "",
    coarse: []const u8 = "",
    confidence: f32 = 0.0,
};

const SttJson = struct {
    text: []const u8 = "",
    mood: ?MoodJson = null,
};

const HttpTtsStreamHandle = struct {
    gpa: Allocator,
    client: http.TtsStreamClient,

    fn asStream(self: *@This()) voice_mod.backend.TtsStream {
        return .{
            .ctx = self,
            .sendTextFn = sendText,
            .sendFinishFn = sendFinish,
            .readFrameFn = readFrame,
            .abortFn = abort,
            .closeFn = close,
        };
    }

    fn sendText(raw: *anyopaque, text: []const u8, src_end: u32) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return self.client.sendText(text, src_end);
    }

    fn sendFinish(raw: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return self.client.sendFinish();
    }

    fn readFrame(raw: *anyopaque, gpa: Allocator, scratch: *std.ArrayList(u8)) ?voice_mod.backend.TtsFrame {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const fr = self.client.readFrame(gpa, scratch) orelse return null;
        return .{
            .tag = fr.tag,
            .spoken_src_end = fr.spoken_src_end,
            .payload = fr.payload,
        };
    }

    fn abort(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.client.abort();
    }

    fn close(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.client.close();
        self.gpa.destroy(self);
    }
};

/// Returns the `voice.Backend` vtable bound to `app`.
pub fn backendFor(app: *VoiceApp) voice_mod.Backend {
    return .{
        .ctx = app,
        .transcribeFn = transcribe,
        .decideFn = decide,
        .warmFn = warm,
        .openTtsStreamFn = openTtsStream,
        .streamTtsChunkFn = streamTtsChunk,
        .runTurnFn = runTurn,
        .cancelTurnFn = cancelTurn,
        .recordHeardFn = recordHeard,
        .prepareImagesFn = prepareImages,
        .bundleUserTextFn = bundleUserText,
    };
}

fn copySid(app: *VoiceApp, gpa: Allocator) Allocator.Error![]u8 {
    app.mu.lockUncancelable(app.io);
    defer app.mu.unlock(app.io);
    return try gpa.dupe(u8, app.session_id);
}

fn transcribe(raw: *anyopaque, gpa: Allocator, wav: []const u8, lang: []const u8) voice_mod.backend.BackendError!voice_mod.backend.SttResult {
    const app: *VoiceApp = @ptrCast(@alignCast(raw));
    var resp = http.postAudioWav(gpa, app.io, app.endpoint, "/v1/audio/transcriptions?mood=true", wav, lang) catch return error.Unavailable;
    defer resp.deinit(gpa);
    if (resp.status == 507) return error.InsufficientMemory;
    if (resp.status != 200) return error.HttpError;

    var parsed = std.json.parseFromSlice(SttJson, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return error.MalformedResponse;
    defer parsed.deinit();

    const text = try gpa.dupe(u8, parsed.value.text);
    errdefer gpa.free(text);
    var mood_opt: ?voice_mod.backend.MoodInfo = null;
    errdefer if (mood_opt) |*m| m.deinit(gpa);
    if (parsed.value.mood) |m| {
        mood_opt = .{
            .label = if (m.label.len > 0) try gpa.dupe(u8, m.label) else &.{},
            .coarse = if (m.coarse.len > 0) try gpa.dupe(u8, m.coarse) else &.{},
            .confidence = m.confidence,
        };
    }
    return .{ .text = text, .mood = mood_opt };
}

fn decide(raw: *anyopaque, gpa: Allocator, preset: []const u8, wav: []const u8) voice_mod.backend.BackendError!voice_mod.backend.DecideResult {
    const app: *VoiceApp = @ptrCast(@alignCast(raw));
    const dec = http.postAudioDecide(gpa, app.io, app.endpoint, preset, wav) catch return error.Unavailable;
    return .{
        .probability = dec.probability,
        .noul_logit = dec.noul_logit,
        .elapsed_ms = dec.elapsed_ms,
    };
}

fn warm(raw: *anyopaque, gpa: Allocator, voice_name: []const u8, lang: []const u8) voice_mod.backend.WarmOutcome {
    const app: *VoiceApp = @ptrCast(@alignCast(raw));
    const WarmPayload = struct { voice: []const u8, language: []const u8 };
    const body = std.json.Stringify.valueAlloc(gpa, WarmPayload{
        .voice = voice_name,
        .language = lang,
    }, .{}) catch return .{ .failed = .{ .component = .voice } };
    defer gpa.free(body);

    if (http.requestJson(gpa, app.io, app.endpoint, "POST", "/v1/audio/warm", body)) |*r_const| {
        var r = r_const.*;
        defer r.deinit(gpa);
        return voice_mod.backend.classifyWarmResponse(gpa, r.status, r.body);
    } else |err| {
        log.warn("voice tts warm failed: {t}", .{err});
        return .{ .failed = .{
            .component = .voice,
            .message = gpa.dupe(u8, "voice backend unreachable") catch null,
        } };
    }
}

fn openTtsStream(
    raw: *anyopaque,
    gpa: Allocator,
    voice_name: []const u8,
    lang: []const u8,
    speed: f32,
    style: ?voice_mod.splitter.VoiceStyle,
) ?voice_mod.backend.TtsStream {
    const app: *VoiceApp = @ptrCast(@alignCast(raw));
    const style_str: ?[]const u8 = if (style) |s| s.asStr() else null;
    const client = http.TtsStreamClient.open(app.io, app.endpoint, voice_name, lang, speed, style_str) catch return null;
    const handle = gpa.create(HttpTtsStreamHandle) catch {
        var c = client;
        c.close();
        return null;
    };
    handle.* = .{ .gpa = gpa, .client = client };
    return handle.asStream();
}

fn streamTtsChunk(
    raw: *anyopaque,
    gpa: Allocator,
    text: []const u8,
    voice_name: []const u8,
    lang: []const u8,
    speed: f32,
    style: ?voice_mod.splitter.VoiceStyle,
    cancel_flag: *const std.atomic.Value(bool),
    cb: voice_mod.backend.PcmCallback,
) voice_mod.backend.BackendError!void {
    const app: *VoiceApp = @ptrCast(@alignCast(raw));
    const SpeechPayload = struct {
        model: []const u8 = "voxtream3",
        input: []const u8,
        voice: []const u8,
        language: []const u8,
        response_format: []const u8 = "pcm",
        speed: f32,
        style: ?[]const u8 = null,
    };
    const body = try std.json.Stringify.valueAlloc(gpa, SpeechPayload{
        .input = text,
        .voice = voice_name,
        .language = lang,
        .speed = speed,
        .style = if (style) |s| s.asStr() else null,
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(body);

    const Bridge = struct {
        cb: voice_mod.backend.PcmCallback,

        fn onBytes(ctx_ptr: *anyopaque, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            return self.cb.onBytesFn(self.cb.ctx, bytes);
        }
    };
    var b: Bridge = .{ .cb = cb };
    http.streamAudioPcm(
        gpa,
        app.io,
        app.endpoint,
        "/v1/audio/speech",
        body,
        cancel_flag,
        .{ .ctx = &b, .onBytesFn = Bridge.onBytes },
    ) catch return error.HttpError;
}

fn runTurn(
    raw: *anyopaque,
    gpa: Allocator,
    params: voice_mod.backend.TurnParams,
    cancel_flag: *const std.atomic.Value(bool),
    _: *const std.atomic.Value(bool),
    cb: voice_mod.backend.TurnCallback,
) voice_mod.backend.BackendError!void {
    const app: *VoiceApp = @ptrCast(@alignCast(raw));
    const sid = try copySid(app, gpa);
    defer gpa.free(sid);

    const turn_path = try gpa.print("/sessions/{s}/turns", .{sid});
    defer gpa.free(turn_path);

    const voice_tools = [_][]const u8{ "read", "edit", "bash", "eval", "delegate_async", "task_status", "message_task", "cancel_task" };
    const req_payload: protocol.TurnRequest = .{
        .content = params.content,
        .images = params.images,
        .allowed_tools = if (params.source == null) &voice_tools else null,
        .reasoning_effort = params.reasoning_effort,
        .source = params.source,
        .task_id = params.task_id,
        .approvals = params.approvals,
    };
    const req_body = try std.json.Stringify.valueAlloc(gpa, req_payload, .{ .emit_null_optional_fields = false });
    defer gpa.free(req_body);

    const SseBridge = struct {
        gpa: Allocator,
        cb: voice_mod.backend.TurnCallback,

        fn onJsonLine(ctx_ptr: *anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.gpa, line, .{ .ignore_unknown_fields = true }) catch return;
            defer parsed.deinit();
            self.cb.onEventFn(self.cb.ctx, parsed.value);
        }
    };
    var sb: SseBridge = .{ .gpa = gpa, .cb = cb };
    http.postSseCancelable(
        gpa,
        app.io,
        app.endpoint,
        turn_path,
        req_body,
        cancel_flag,
        .{ .ctx = &sb, .onJsonLineFn = SseBridge.onJsonLine },
    ) catch |err| switch (err) {
        error.DaemonNotRunning => return error.Unavailable,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.HttpError,
    };
}

fn cancelTurn(raw: *anyopaque, gpa: Allocator) void {
    const app: *VoiceApp = @ptrCast(@alignCast(raw));
    const sid = copySid(app, gpa) catch return;
    defer gpa.free(sid);
    const path = gpa.print("/sessions/{s}/cancel", .{sid}) catch return;
    defer gpa.free(path);
    if (http.requestJson(gpa, app.io, app.endpoint, "POST", path, "{}")) |*r_const| {
        var r = r_const.*;
        r.deinit(gpa);
    } else |err| {
        log.warn("voice cancel notify failed: {t}", .{err});
    }
}

fn recordHeard(raw: *anyopaque, gpa: Allocator, heard_bytes: usize) void {
    const app: *VoiceApp = @ptrCast(@alignCast(raw));
    const sid = copySid(app, gpa) catch return;
    defer gpa.free(sid);
    const path = gpa.print("/sessions/{s}/heard", .{sid}) catch return;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.HeardRequest{
        .heard_bytes = heard_bytes,
    }, .{ .emit_null_optional_fields = false }) catch return;
    defer gpa.free(body);
    if (http.requestJson(gpa, app.io, app.endpoint, "PATCH", path, body)) |*r_const| {
        var r = r_const.*;
        r.deinit(gpa);
    } else |err| {
        log.warn("voice heard notify failed: {t}", .{err});
    }
}

fn prepareImages(raw: *anyopaque, gpa: Allocator) ?[]u8 {
    const app: *VoiceApp = @ptrCast(@alignCast(raw));
    app.mu.lockUncancelable(app.io);
    const want = app.screen_vision;
    app.mu.unlock(app.io);
    if (!want) return null;
    return screen.captureDesktopDataUri(gpa, app.io) catch null;
}

fn bundleUserText(raw: *anyopaque, gpa: Allocator, user_text: []const u8) ?[]u8 {
    _ = gpa;
    const app: *VoiceApp = @ptrCast(@alignCast(raw));
    return app.drainAndBundlePendingTasks(user_text);
}
