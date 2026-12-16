//! `tau imagine` CLI frontend (`tau#13`).
//!
//! Creates (or attaches to) an Art-Director session on `tau daemon`, stages any
//! `--edit` base image (`base.png`) or `--ref` reference image (`refs/ref_rNN.png`)
//! into the session's Artifact Store, and streams live `TurnEvent`s to the terminal.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const render = @import("render.zig");

const Allocator = std.mem.Allocator;

/// Options passed from `cli/root.zig` to `cli/imagine.zig`.
pub const Options = struct {
    endpoint: protocol.Endpoint,
    sessions_dir: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    cwd: []const u8 = ".",
    request: []const u8,
    edit_image: ?[]const u8 = null,
    ref_image: ?[]const u8 = null,
    model: ?[]const u8 = null,
    max_steps: u32 = 16,
    json: bool = false,
};

/// Runs one `tau imagine` Art-Director turn and streams progress to stdout.
pub fn run(gpa: Allocator, io: std.Io, opt: Options) u8 {
    const mode: []const u8 = if (opt.edit_image != null) "edit" else "generate";
    const model_note: []const u8 = opt.model orelse "auto";

    // 1. Create a new Art-Director session unless `-s <id>` was supplied.
    var owned_sid: ?[]u8 = null;
    defer if (owned_sid) |s| gpa.free(s);

    const sid: []const u8 = opt.session_id orelse blk: {
        const sys = gpa.print(
            \\You are `tau imagine`, an expert multimodal Art Director driving local `neutrino-serve` image models.
            \\Mode: {s}. Preferred image model: {s}.
            \\Workflow:
            \\1. Plan a Canonical Scene Spec + 3-6 item atomic Yes/No DSG checklist (use JSON bbox layout for Ideogram 4.6).
            \\2. Use `search_reference` ONLY for real-world/niche visual facts (skip for purely creative prompts).
            \\3. Prefer fast draft batches (`acceleration: "draft"`, `n: 2..4`) before polishing top candidates.
            \\4. Call `audit_image` (blind isolated critic, `compare_with` for pairwise A/B) and `inspect_region` before claiming subtle defects.
            \\5. Never chain > 2 edits linearly (`depth <= 2`); restart from clean ancestor if drift occurs.
            \\6. Optionally call `refine_image` (`thinking=off` re-description + low-denoise pass), then call `finish_imagine` with the winner.
            \\Write image prompts in ENGLISH; reply to the user in their language.
        ,
            .{ mode, model_note },
        ) catch return 1;
        defer gpa.free(sys);

        const new_body = std.json.Stringify.valueAlloc(gpa, .{
            .cwd = opt.cwd,
            .system = sys,
        }, .{ .emit_null_optional_fields = false }) catch return 1;
        defer gpa.free(new_body);

        var resp = http.requestJson(gpa, io, opt.endpoint, "POST", "/sessions", new_body) catch {
            render.writeStderr(io, "tau imagine: failed to connect to tau daemon (start `tau daemon` or pass --no-daemon)\n");
            return 1;
        };
        defer resp.deinit(gpa);
        if (resp.status >= 400) {
            render.writeStderr(io, resp.body);
            render.writeStderr(io, "\n");
            return 1;
        }
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, resp.body, .{}) catch return 1;
        defer parsed.deinit();
        const id_v = if (parsed.value == .object) parsed.value.object.get("id") else null;
        if (id_v == null or id_v.? != .string) return 1;
        owned_sid = gpa.dupe(u8, id_v.?.string) catch return 1;
        break :blk owned_sid.?;
    };

    // 2. Stage any `--edit` or `--ref` image into the session's Artifact Store and attach to the user turn.
    var attached_uris: std.ArrayList([]u8) = .empty;
    defer {
        for (attached_uris.items) |u| gpa.free(u);
        attached_uris.deinit(gpa);
    }

    var prompt_buf: std.ArrayList(u8) = .empty;
    defer prompt_buf.deinit(gpa);
    prompt_buf.appendSlice(gpa, opt.request) catch return 1;

    if (opt.edit_image) |ep| {
        if (stageFile(gpa, io, opt.sessions_dir, sid, ep, "base.png")) |uri| {
            attached_uris.append(gpa, uri) catch return 1;
            prompt_buf.appendSlice(gpa, "\n[EDIT MODE: source \"0\" is the attached base.png image.]") catch return 1;
        } else {
            render.writeStderr(io, "tau imagine: failed to read --edit image file\n");
            return 2;
        }
    }
    if (opt.ref_image) |rp| {
        if (stageFile(gpa, io, opt.sessions_dir, sid, rp, "refs/ref_r01.png")) |uri| {
            attached_uris.append(gpa, uri) catch return 1;
            prompt_buf.appendSlice(gpa, "\n[REFERENCE IMAGE: \"ref_r01\" is attached for ref-to-image conditioning.]") catch return 1;
        } else {
            render.writeStderr(io, "tau imagine: failed to read --ref image file\n");
            return 2;
        }
    }

    if (!opt.json) {
        var hdr_buf: [256]u8 = undefined;
        const hdr = std.mem.print(&hdr_buf, "tau imagine: session {s} (mode={s}, model={s})\n", .{ sid, mode, model_note }) catch "";
        render.writeStdout(io, hdr);
    }

    // 3. Submit the turn and stream SSE events live.
    const imgs_const: []const []const u8 = @ptrCast(attached_uris.items);
    const turn_body = std.json.Stringify.valueAlloc(gpa, .{
        .content = prompt_buf.items,
        .images = imgs_const,
        .max_steps = opt.max_steps,
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(turn_body);

    const path = gpa.print("/sessions/{s}/turns", .{sid}) catch return 1;
    defer gpa.free(path);

    var renderer: render.SseRenderer = .{ .gpa = gpa, .io = io, .json = opt.json };
    http.postSse(gpa, io, opt.endpoint, path, turn_body, .{
        .ctx = &renderer,
        .onJsonLineFn = render.SseRenderer.onLine,
    }) catch {
        render.writeStderr(io, "tau imagine: stream failed\n");
        return 1;
    };
    return if (renderer.had_error) 1 else 0;
}

fn stageFile(
    gpa: Allocator,
    io: std.Io,
    sessions_dir: ?[]const u8,
    sid: []const u8,
    src_path: []const u8,
    rel_dst: []const u8,
) ?[]u8 {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, src_path, gpa, .limited(32 << 20)) catch return null;
    defer gpa.free(raw);

    if (sessions_dir) |sdir| {
        const art_root = gpa.print("{s}/{s}.artifacts", .{ sdir, sid }) catch return null;
        defer gpa.free(art_root);
        const refs_dir = gpa.print("{s}/refs", .{art_root}) catch return null;
        defer gpa.free(refs_dir);
        std.Io.Dir.cwd().createDirPath(io, refs_dir) catch return null;
        const dst = gpa.print("{s}/{s}", .{ art_root, rel_dst }) catch return null;
        defer gpa.free(dst);
        if (std.Io.Dir.cwd().createFile(io, dst, .{ .truncate = true })) |f| {
            defer f.close(io);
            f.writeStreamingAll(io, raw) catch {
                // Best-effort staging; still attach base64 URI to turn.
            };
        } else |_| {
            // Best-effort staging; still attach base64 URI to turn.
        }
    }

    const prefix = "data:image/png;base64,";
    const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
    const out = gpa.alloc(u8, prefix.len + enc_len) catch return null;
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len..], raw);
    return out;
}
