//! Dedicated unit tests for tickets `#72` (tolerant audit parser, exact first-round drafts,
//! streamed model name preservation, `set_plan` `"rounds":"null"` + named field errors,
//! `drafts: 1` full size & `finish_imagine` auto-promotion to chosen megapixels with OOM warning)
//! and `#74` (region edit matches source size, fits non-16-multiple source, human error messages,
//! 2-same-error loop breaker).

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const director = @import("tools_director.zig");

const caps_4mp_json: []const u8 =
    \\{
    \\  "image": {
    \\    "enabled": true,
    \\    "region_edit": true,
    \\    "default_model": "qwen-image-2.1-turbo",
    \\    "models": [
    \\      {
    \\        "id": "qwen-image-2.1-turbo",
    \\        "family": "Qwen-Image-2.1",
    \\        "prompt_format": "natural_text",
    \\        "supports_lora": true,
    \\        "supports_rgba": true,
    \\        "default_steps": 6,
    \\        "sizes": {
    \\          "multiple": 16,
    \\          "min_side": 256,
    \\          "max_side": 2560,
    \\          "max_pixels": 4300000,
    \\          "max_ratio": 4.0,
    \\          "presets": [
    \\            {"aspect": "3:2", "tier": "draft", "w": 1264, "h": 848},
    \\            {"aspect": "3:2", "tier": "full", "w": 2528, "h": 1696}
    \\          ]
    \\        }
    \\      }
    \\    ]
    \\  }
    \\}
;

fn makeSolidPng(gpa: std.mem.Allocator, w: u32, h: u32) ![]u8 {
    const pix = try gpa.alloc(u8, @as(usize, w) * h * 3);
    defer gpa.free(pix);
    @memset(pix, 120);
    return art.png.encodePngRgb(gpa, .{ .width = w, .height = h, .pixels = pix });
}

fn makeSolidPngB64(gpa: std.mem.Allocator, w: u32, h: u32) ![]u8 {
    const raw = try makeSolidPng(gpa, w, h);
    defer gpa.free(raw);
    const out = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    _ = std.base64.standard.Encoder.encode(out, raw);
    return out;
}

test "#72.1: auditor response with 1 broken verdict out of 6 keeps the other 5 (both intact and truncated JSON)" {
    const gpa = std.testing.allocator;

    // Case A: valid outer JSON, verdict c4 is broken (`pass` is a string instead of bool), `accepted` omitted!
    const broken_one =
        \\{ "verdicts": [
        \\  {"id":"c1","pass":true,"note":"boat ok","bbox":[350,230,760,790]},
        \\  {"id":"c2","pass":true,"note":"water ok","bbox":null},
        \\  {"id":"c3","pass":false,"note":"missing oar","bbox":[100,200,400,500]},
        \\  {"id":"c4","pass":"maybe","note":"broken entry"},
        \\  {"id":"c5","pass":true,"note":"sky ok","bbox":null},
        \\  {"id":"c6","pass":true,"note":"lighting ok","bbox":null}
        \\]}
    ;
    var aud_a = try dstore.parseAuditResponse(gpa, 1, broken_one, &.{});
    defer aud_a.deinit();
    try std.testing.expectEqual(@as(usize, 5), aud_a.record.verdicts.len);
    try std.testing.expect(!aud_a.record.accepted);
    try std.testing.expectEqual(@as(usize, 1), aud_a.record.failed_ids.len);
    try std.testing.expectEqualStrings("c3", aud_a.record.failed_ids[0]);

    // Case B: truncated mid-6th verdict (e.g. token limit cut it off) -> salvages the first 5!
    const truncated =
        \\{"verdicts":[{"id":"c1","pass":true,"note":"ok","bbox":null},{"id":"c2","pass":true,"note":"ok","bbox":null},{"id":"c3","pass":true,"note":"ok","bbox":null},{"id":"c4","pass":true,"note":"ok","bbox":null},{"id":"c5","pass":true,"note":"ok","bbox":null},{"id":"c6","pass":tr
    ;
    var aud_b = try dstore.parseAuditResponse(gpa, 1, truncated, &.{});
    defer aud_b.deinit();
    try std.testing.expectEqual(@as(usize, 5), aud_b.record.verdicts.len);
    try std.testing.expect(aud_b.record.accepted);
}

test "#72.2+#72.3: limits.drafts=4 draws 4 drafts even if director asks for 2, and streamed reply records real model name" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeSolidPngB64(gpa, 4, 4);
    defer gpa.free(png_b64);

    var caps = try dc.parseCapabilities(gpa, caps_4mp_json);
    defer caps.deinit(gpa);

    // Simulate streamed Neutrino response omitting `"model"` (`omit_model_in_resp = true`).
    var mock: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64, .omit_model_in_resp = true };
    defer mock.deinit();

    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-72-d4", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);
    try dstore.applyTurnLimits(gpa, mock.backend(), "s-72-d4", &ctx.tracker, .{ .drafts = 4, .check = true, .rounds = 3 }, "rowboat");

    var res = try v1.execute(gpa, &ctx, "generate_image",
        \\{"prompt":"wooden rowboat on calm lake","aspect":"3:2","n":2,"tier":"draft"}
    );
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"n\":4") != null);
    try std.testing.expect(std.mem.find(u8, res.output, "drew 4 draft(s) as requested by the user instead of 2") != null);
    try std.testing.expectEqual(@as(usize, 4), ctx.tracker.iters.items.len);

    // `iters/iter_01.json` MUST record `"qwen-image-2.1-turbo"`, NEVER `"unknown"`!
    const v1_raw = try mock.backend().getArtifact(gpa, "s-72-d4", "iters/iter_01.json");
    defer gpa.free(v1_raw);
    try std.testing.expect(std.mem.find(u8, v1_raw, "\"model\":\"qwen-image-2.1-turbo\"") != null);
    try std.testing.expect(std.mem.find(u8, v1_raw, "\"unknown\"") == null);
}

test "#72.4: set_plan accepts rounds as string 'null' / 'unlimited' and names bad field on error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var mock: v1.MockBackend = .{ .gpa = gpa };
    defer mock.deinit();
    var caps: dc.CapabilitiesInfo = .{ .image_enabled = true };
    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-72-plan", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);
    try dstore.applyTurnLimits(gpa, mock.backend(), "s-72-plan", &ctx.tracker, .{ .drafts = 1, .check = true, .rounds = null }, "lake");

    var r_str_null = try director.execute(gpa, &ctx, "set_plan",
        \\{"request":"lake","checklist":[{"id":"c1","text":"calm lake"}],"rounds":"null"}
    );
    defer r_str_null.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_str_null.exit_code);
    try std.testing.expectEqual(@as(?u32, null), ctx.tracker.limits.rounds);

    var r_unlim = try director.execute(gpa, &ctx, "set_plan",
        \\{"request":"lake","checklist":[{"id":"c1","text":"calm lake"}],"rounds":"unlimited"}
    );
    defer r_unlim.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_unlim.exit_code);
    try std.testing.expectEqual(@as(?u32, null), ctx.tracker.limits.rounds);

    var r_bad = try director.execute(gpa, &ctx, "set_plan",
        \\{"request":"lake","checklist":[{"id":"c1","text":"calm lake"}],"rounds":"forever_broken"}
    );
    defer r_bad.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 2), r_bad.exit_code);
    try std.testing.expect(std.mem.find(u8, r_bad.output, "'rounds'") != null);
}

test "#72.5: drafts=1 draws at 4MP (2528x1696) at once; 4 drafts + finish_imagine promotes draft 2 to 2528x1696 (and warns on OOM)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const png_b64 = try makeSolidPngB64(gpa, 4, 4);
    defer gpa.free(png_b64);

    var caps = try dc.parseCapabilities(gpa, caps_4mp_json);
    defer caps.deinit(gpa);

    // Part A: `megapixels: 4`, `aspect: "3:2"`, `drafts: 1` -> drawn directly at 2528x1696!
    var mock1: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock1.deinit();
    var ctx1: v1.ToolContext = .{ .io = io, .session_id = "s-72-1p", .taste_dir = "/tmp", .caps = &caps, .backend = mock1.backend() };
    defer ctx1.deinit(gpa);
    try dstore.applyTurnLimits(gpa, mock1.backend(), "s-72-1p", &ctx1.tracker, .{ .drafts = 1, .check = true, .rounds = 3 }, "boat");
    try dstore.applyTurnImagePrefs(gpa, mock1.backend(), "s-72-1p", &ctx1.tracker, .{ .aspect = "3:2", .megapixels = 4.0 }, "boat");

    var r1 = try v1.execute(gpa, &ctx1, "generate_image",
        \\{"prompt":"wooden rowboat","aspect":"3:2","tier":"draft"}
    );
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r1.exit_code);
    try std.testing.expect(std.mem.find(u8, mock1.last_image_body.?, "\"width\":2528,\"height\":1696") != null);

    // Part B: `megapixels: 4`, `drafts: 4`, draft 2 accepted -> `finish_imagine` auto-promotes draft 2 to 2528x1696 with same scene/seed!
    var mock4: v1.MockBackend = .{ .gpa = gpa, .png_b64 = png_b64 };
    defer mock4.deinit();
    var ctx4: v1.ToolContext = .{ .io = io, .session_id = "s-72-4p", .taste_dir = "/tmp", .caps = &caps, .backend = mock4.backend() };
    defer ctx4.deinit(gpa);
    try dstore.applyTurnLimits(gpa, mock4.backend(), "s-72-4p", &ctx4.tracker, .{ .drafts = 4, .check = true, .rounds = 3 }, "boat");
    try dstore.applyTurnImagePrefs(gpa, mock4.backend(), "s-72-4p", &ctx4.tracker, .{ .aspect = "3:2", .megapixels = 4.0 }, "boat");

    var r4 = try v1.execute(gpa, &ctx4, "generate_image",
        \\{"prompt":"wooden rowboat on calm lake","aspect":"3:2","n":4,"tier":"draft"}
    );
    defer r4.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, mock4.last_image_body.?, "\"width\":1264,\"height\":848") != null);

    var r_fin = try director.execute(gpa, &ctx4, "finish_imagine",
        \\{"source":"2","summary":"second draft is best"}
    );
    defer r_fin.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_fin.exit_code);
    try std.testing.expect(std.mem.find(u8, r_fin.output, "promoted draft '2'") != null);
    try std.testing.expect(std.mem.find(u8, r_fin.output, "2528x1696") != null);
    try std.testing.expect(std.mem.find(u8, mock4.last_image_body.?, "\"width\":2528,\"height\":1696") != null);
    try std.testing.expect(std.mem.find(u8, mock4.last_image_body.?, "\"seed\":43") != null);
    try std.testing.expect(std.mem.find(u8, mock4.last_image_body.?, "wooden rowboat on calm lake") != null);

    // Part C: If the card fails (OOM) during promotion -> keeps draft as final.png AND tells the user!
    mock4.image_raw_override = "{\"type\":\"error\",\"message\":\"VramExhausted\"}";
    var r_oom = try director.execute(gpa, &ctx4, "finish_imagine",
        \\{"source":"2","summary":"best draft"}
    );
    defer r_oom.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_oom.exit_code);
    try std.testing.expect(std.mem.find(u8, r_oom.output, "tell the user") != null);
    try std.testing.expect(std.mem.find(u8, r_oom.output, "graphics card ran out of memory") != null);
}

test "#74: region edit matches 1264x848 source despite megapixels=4, fits non-16-multiple source, translates errors, blocks 3rd identical failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const draft_png = try makeSolidPng(gpa, 1264, 848);
    defer gpa.free(draft_png);
    const small_b64 = try makeSolidPngB64(gpa, 16, 16);
    defer gpa.free(small_b64);

    var caps = try dc.parseCapabilities(gpa, caps_4mp_json);
    defer caps.deinit(gpa);

    // Simulated Neutrino refusing ANY edit size other than 1264x848 (`RegionSizeMismatch`).
    var mock: v1.MockBackend = .{
        .gpa = gpa,
        .png_b64 = small_b64,
        .require_edit_w = 1264,
        .require_edit_h = 848,
    };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-74", "iters/iter_01.png", draft_png);

    var ctx: v1.ToolContext = .{ .io = io, .session_id = "s-74", .taste_dir = "/tmp", .caps = &caps, .backend = mock.backend() };
    defer ctx.deinit(gpa);
    try dstore.applyTurnImagePrefs(gpa, mock.backend(), "s-74", &ctx.tracker, .{ .aspect = "3:2", .megapixels = 4.0 }, "add moon");

    // 1. Region edit MUST send 1264x848 (matching source) even with `megapixels: 4` and `tier: "full"`.
    var r_reg = try v1.execute(gpa, &ctx, "edit_image",
        \\{"prompt":"put a full moon in the sky","sources":["1"],"region":[80,550,400,900],"aspect":"3:2","tier":"full"}
    );
    defer r_reg.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_reg.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"width\":1264,\"height\":848") != null);
    try std.testing.expect(std.mem.find(u8, r_reg.output, "region edit kept source size 1264x848") != null);

    // 2. Non-multiple-of-16 source (100x70) is fitted to 96x64, saved as a version, and edited at 96x64!
    const odd_png = try makeSolidPng(gpa, 100, 70);
    defer gpa.free(odd_png);
    mock.require_edit_w = 96;
    mock.require_edit_h = 64;
    try mock.backend().putArtifact(gpa, "s-74", "base.png", odd_png);

    var r_fit = try v1.execute(gpa, &ctx, "edit_image",
        \\{"prompt":"change sky color","sources":["0"],"region":[0,0,500,500]}
    );
    defer r_fit.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_fit.exit_code);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "\"width\":96,\"height\":64") != null);
    try std.testing.expect(std.mem.find(u8, r_fit.output, "fitted non-16-multiple source to 96x64") != null);

    // 3. Raw Zig/Neutrino errors are translated to plain English, and a 3rd identical failure is blocked without calling backend!
    mock.image_raw_override = "{\"type\":\"error\",\"message\":\"image generation failed: RegionSizeMismatch\"}";
    const calls_before = mock.image_calls;

    var e1 = try v1.execute(gpa, &ctx, "edit_image", "{\"prompt\":\"try 1\",\"sources\":[\"1\"],\"region\":[0,0,500,500]}");
    defer e1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 1), e1.exit_code);
    try std.testing.expect(std.mem.find(u8, e1.output, "RegionSizeMismatch") == null);
    try std.testing.expect(std.mem.find(u8, e1.output, "must match the exact pixel dimensions") != null);

    var e2 = try v1.execute(gpa, &ctx, "edit_image", "{\"prompt\":\"try 2\",\"sources\":[\"1\"],\"region\":[0,0,500,500]}");
    defer e2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 1), e2.exit_code);
    try std.testing.expect(std.mem.find(u8, e2.output, "failed twice in a row") != null);
    try std.testing.expectEqual(calls_before + 2, mock.image_calls);

    // 3rd call is blocked BEFORE hitting backend (`image_calls` stays at `calls_before + 2`)!
    var e3 = try v1.execute(gpa, &ctx, "edit_image", "{\"prompt\":\"try 3\",\"sources\":[\"1\"],\"region\":[0,0,500,500]}");
    defer e3.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 2), e3.exit_code);
    try std.testing.expectEqual(calls_before + 2, mock.image_calls);
    try std.testing.expect(std.mem.find(u8, e3.output, "never silently replace") != null or std.mem.find(u8, e3.output, "NOT silently replace") != null);
}
