//! Background event & telemetry pollers for `tau-assistant` (`GET /sessions/:id/events`
//! long-poll for async `delegate_async` tasks and `GET /llm/telemetry` VRAM/tok/s refresh).

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const voice = @import("root.zig");

const log = std.log.scoped(.voice);
const VoiceApp = voice.VoiceApp;

/// Long-polls `GET /sessions/:id/events` to deliver background `delegate_async` completions.
pub fn eventsWorkerMain(app: *VoiceApp) void {
    var cursor: u64 = 0;
    while (!app.quit_flag.load(.acquire)) {
        app.mu.lockUncancelable(app.io);
        const sid = app.gpa.dupe(u8, app.session_id) catch {
            app.mu.unlock(app.io);
            return;
        };
        app.mu.unlock(app.io);
        defer app.gpa.free(sid);

        const path = app.gpa.print("/sessions/{s}/events?after={d}&wait_ms=2500", .{ sid, cursor }) catch return;
        defer app.gpa.free(path);

        const EvSink = struct {
            app: *VoiceApp,
            cursor: *u64,

            fn onJsonLine(raw_ctx: *anyopaque, payload: []const u8) void {
                const self: *@This() = @ptrCast(@alignCast(raw_ctx));
                const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.app.gpa, payload, .{
                    .ignore_unknown_fields = true,
                }) catch return;
                defer parsed.deinit();
                const ev = parsed.value;
                self.cursor.* += 1;

                if (ev.type == .task_done) {
                    const summary = ev.text orelse ev.message orelse "tâche terminée";
                    const tid = ev.task_id orelse "task";
                    const status = ev.status orelse "done";
                    self.app.handleTaskDone(tid, status, summary);
                } else if (ev.type == .task_progress) {
                    const msg = ev.text orelse ev.message orelse "";
                    const tid = ev.task_id orelse "task";
                    handleTaskProgress(self.app, tid, msg, ev.notify_parent orelse false);
                }
            }
        };

        var ev_sink: EvSink = .{ .app = app, .cursor = &cursor };
        http.getSseCancelable(
            app.gpa,
            app.io,
            app.endpoint,
            path,
            &app.quit_flag,
            .{ .ctx = &ev_sink, .onJsonLineFn = EvSink.onJsonLine },
        ) catch {
            app.io.sleep(.fromMilliseconds(400), .awake) catch |err| {
                log.warn("events worker backoff sleep interrupted: {t}", .{err});
            };
        };
    }
}

const DaemonTelemetryJson = struct {
    ok: bool = false,
    active_slots: u32 = 0,
    max_slots: u32 = 0,
    queued_requests: u32 = 0,
    running_tasks: u32 = 0,
    decode_tps: f64 = 0.0,
    prefill_tps: f64 = 0.0,
    vram_used_mib: u64 = 0,
    vram_total_mib: u64 = 0,
    vram_ceiling_mib: u64 = 0,
    moe_vram_mib: u64 = 0,
    moe_host_mib: u64 = 0,
    moe_resident_pct: f64 = 0.0,
    kv_vram_mib: u64 = 0,
    kv_host_mib: u64 = 0,
    vis_vram_mib: u64 = 0,
    stt_vram_mib: u64 = 0,
    tts_vram_mib: u64 = 0,
    jev_vram_mib: u64 = 0,
    img_vram_mib: u64 = 0,
    aux_vram_mib: u64 = 0,
    aux_pinned_mib: u64 = 0,
    ram_used_mib: u64 = 0,
    ram_total_mib: u64 = 0,
};

/// Polls `GET /llm/telemetry` on `tau daemon` every 200 ms to refresh aggregated
/// multi-agent prefill/decode tok/s, working agent count, and atomic VRAM/RAM breakdown.
pub fn statsWorkerMain(app: *VoiceApp) void {
    while (!app.quit_flag.load(.acquire)) {
        if (http.requestJson(app.gpa, app.io, app.endpoint, "GET", "/llm/telemetry", null)) |*r_const| {
            var r = r_const.*;
            defer r.deinit(app.gpa);
            if (r.status == 200) {
                if (std.json.parseFromSlice(DaemonTelemetryJson, app.gpa, r.body, .{ .ignore_unknown_fields = true })) |parsed| {
                    defer parsed.deinit();
                    const v = parsed.value;
                    app.mu.lockUncancelable(app.io);
                    app.llm_telemetry = .{
                        .connected = v.ok,
                        .active_slots = v.active_slots,
                        .max_slots = v.max_slots,
                        .queued_requests = v.queued_requests,
                        .running_tasks = v.running_tasks,
                        .decode_tps = v.decode_tps,
                        .prefill_tps = v.prefill_tps,
                        .vram_used_mib = v.vram_used_mib,
                        .vram_total_mib = v.vram_total_mib,
                        .vram_ceiling_mib = v.vram_ceiling_mib,
                        .moe_vram_mib = v.moe_vram_mib,
                        .moe_host_mib = v.moe_host_mib,
                        .moe_resident_pct = v.moe_resident_pct,
                        .kv_vram_mib = v.kv_vram_mib,
                        .kv_host_mib = v.kv_host_mib,
                        .vis_vram_mib = v.vis_vram_mib,
                        .stt_vram_mib = v.stt_vram_mib,
                        .tts_vram_mib = v.tts_vram_mib,
                        .jev_vram_mib = v.jev_vram_mib,
                        .img_vram_mib = v.img_vram_mib,
                        .aux_vram_mib = v.aux_vram_mib,
                        .aux_pinned_mib = v.aux_pinned_mib,
                        .ram_used_mib = v.ram_used_mib,
                        .ram_total_mib = v.ram_total_mib,
                    };
                    app.active_tasks = v.running_tasks;
                    app.mu.unlock(app.io);
                } else |err| {
                    log.debug("voice telemetry JSON parse failed: {t}", .{err});
                }
            }
        } else |err| {
            log.debug("voice telemetry poll failed: {t}", .{err});
        }

        app.io.sleep(.fromMilliseconds(200), .awake) catch break;
    }
}

fn handleTaskProgress(app: *VoiceApp, tid: []const u8, msg: []const u8, notify_parent: bool) void {
    if (msg.len == 0) return;
    var cur_state: voice.tui.VoiceState = .idle;
    app.mu.lockUncancelable(app.io);
    cur_state = app.state;
    var item: voice.tui.TranscriptItem = .{ .role = .system };
    item.text.print(app.gpa, "⏳ [{s}] {s}", .{ tid, msg }) catch |err| {
        log.warn("async progress append failed: {t}", .{err});
    };
    app.items.append(app.gpa, item) catch {
        item.deinit(app.gpa);
        app.mu.unlock(app.io);
        return;
    };
    var nbuf: [64]u8 = undefined;
    const clip = msg[0..@min(msg.len, 42)];
    const nmsg = std.mem.print(&nbuf, "⏳ {s}: {s}", .{ tid, clip }) catch "⏳ task progress";
    app.setNoticeLocked(nmsg);
    if (notify_parent and cur_state == .recording) {
        app.pending_task_notes.print(app.gpa, "[preliminary report from running task {s}]\n{s}\n", .{ tid, msg }) catch |err| {
            log.warn("progress pending note append failed: {t}", .{err});
        };
        app.mu.unlock(app.io);
        return;
    }
    app.mu.unlock(app.io);

    if (!notify_parent) return;
    if (cur_state == .speaking or cur_state == .thinking) return;

    const wakeup_body = app.gpa.print(
        "[preliminary report from running background task {s} — share this update concisely in your own voice; the task is still running, do not re-delegate]\n{s}",
        .{ tid, msg },
    ) catch return;
    app.launchWakeupTurn("task_progress", tid, wakeup_body);
}
