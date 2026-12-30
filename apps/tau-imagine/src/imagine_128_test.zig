//! Deterministic unit tests for `#128`:
//! - Plain text `prompt` for Ideogram routes through the prompt writer as a brief (1 call, no refusal).
//! - Edit check (identical for hand-written JSON and writer JSON, without `region`):
//!   - keep-only elements (`existing skyscrapers unchanged...`) lose their `bbox` and move to `background`;
//!   - full-width / full-height elements ending within 12% of an edge snap to the edge (`900 -> 1000`);
//!   - tool output states what was changed;
//!   - localized elements near an edge (caption `[880,100,960,900]`) are NOT moved.
//! - Built-in `ideogram-4.6.edit` guide instructs boxing only what changes and covering the whole picture.
//! - Pure-pixel 4-edge audit check in edit mode:
//!   - flags the bottom black-band defect even when the VLM accepts ("City composition preserved");
//!   - accepts the fixed edit with buildings restored to the bottom;
//!   - ignores an already-dark smooth night sky in the source;
//!   - ignores a black border explicitly requested by the user.

const std = @import("std");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const dstore = @import("director_store.zig");
const guides = @import("guides.zig");
const ideo_lint = @import("ideogram_lint.zig");
const edge_check = @import("edge_check.zig");
const v1 = @import("tools_v1.zig");
const director = @import("tools_director.zig");

const Allocator = std.mem.Allocator;

fn makeIdeogramCaps(gpa: Allocator) !dc.CapabilitiesInfo {
    return dc.parseCapabilities(gpa,
        \\{"llm":{"vision":true},"image":{"enabled":true,"default_model":"ideogram-4.6","models":[
        \\  {"id":"ideogram-4.6","family":"Ideogram-4.6","prompt_format":"json_bbox","default_steps":12,"supports_region":true}
        \\]}}
    );
}

fn encodeB64(gpa: Allocator, bytes: []const u8) ![]u8 {
    const len = std.base64.standard.Encoder.calcSize(bytes.len);
    const out = try gpa.alloc(u8, len);
    _ = std.base64.standard.Encoder.encode(out, bytes);
    return out;
}

/// Synthesizes a 64x64 night city image:
/// - top 35% (y = 0..22): dark smooth night sky (luma ~10..14, low gradient)
/// - bottom 65% (y = 22..64): dark buildings (luma ~14) with lit windows (luma ~70..90),
///   giving mean brightness ~24..28 in the bottom band (matching `#128`'s 21..29 source!).
fn makeNightCityPng(gpa: Allocator, blackout_bottom_12pct: bool, black_border_all_edges: bool) ![]u8 {
    const w: u32 = 64;
    const h: u32 = 64;
    const pix = try gpa.alloc(u8, w * h * 3);
    defer gpa.free(pix);

    for (0..h) |y| {
        for (0..w) |x| {
            const p = (y * w + x) * 3;
            if (black_border_all_edges and (y < 6 or y >= h - 6 or x < 6 or x >= w - 6)) {
                pix[p + 0] = 4;
                pix[p + 1] = 4;
                pix[p + 2] = 4;
                continue;
            }
            if (blackout_bottom_12pct and y >= 56) {
                // Smooth black band (brightness 10 down to 6 — matches `#128` real bug!)
                const v: u8 = if (y < 59) 10 else 6;
                pix[p + 0] = v;
                pix[p + 1] = v;
                pix[p + 2] = v;
                continue;
            }
            if (y < 22) {
                // Dark smooth night sky (already dark & smooth in source).
                const sky_v: u8 = @intCast(8 + (y / 4));
                pix[p + 0] = sky_v;
                pix[p + 1] = sky_v + 2;
                pix[p + 2] = sky_v + 8;
            } else {
                // Detailed city skyline with lit windows on every column/row all the way to y=63.
                const is_window = ((x % 4 == 1) and (y % 3 == 1));
                const is_edge_facade = (x % 8 == 0);
                if (is_window) {
                    pix[p + 0] = 95;
                    pix[p + 1] = 85;
                    pix[p + 2] = 60;
                } else if (is_edge_facade) {
                    pix[p + 0] = 32;
                    pix[p + 1] = 34;
                    pix[p + 2] = 40;
                } else {
                    pix[p + 0] = 14;
                    pix[p + 1] = 15;
                    pix[p + 2] = 18;
                }
            }
        }
    }
    return art.png.encodePngRgb(gpa, .{ .width = w, .height = h, .pixels = pix });
}

test "imagine #128: edit check removes bbox from keep-only element, snaps full-width near-edge bbox, and leaves caption untouched" {
    const gpa = std.testing.allocator;

    // 1. Exact `#128` scenario: hand-written JSON with keep-only skyscraper box `[350,0,900,1000]`
    //    AND a changing storm-lit skyline element `[350,0,900,1000]` AND a bottom caption `[880,100,960,900]`.
    const before_json =
        \\{"high_level_description":"Night city under a violent thunderstorm","style_description":{"aesthetics":"cinematic","lighting":"dramatic lightning","photo":"35mm night photo","medium":"photograph","color_palette":["#0B1020","#DCE8FF"]},"compositional_deconstruction":{"background":"stormy night atmosphere","elements":[{"type":"obj","bbox":[0,0,400,1000],"desc":"violent dark storm clouds with bright lightning bolts"},{"type":"obj","bbox":[350,0,900,1000],"desc":"existing skyscrapers unchanged from the source"},{"type":"obj","bbox":[350,0,900,1000],"desc":"rain-soaked skyscrapers lit by blue lightning flashes"},{"type":"text","bbox":[880,100,960,900],"text":"STORM NIGHT","desc":"clean white sans-serif caption"},{"type":"obj","bbox":[880,100,960,900],"desc":"translucent caption plaque"}]}}
    ;

    var res = try ideo_lint.lintAndNormalizeForOp(gpa, before_json, true, .{ .is_edit = true, .has_region = false });
    defer res.deinit(gpa);
    try std.testing.expect(res.valid);
    try std.testing.expect(res.adjustments != null);
    try std.testing.expect(std.mem.find(u8, res.adjustments.?, "removed bbox from unchanged element") != null);
    try std.testing.expect(std.mem.find(u8, res.adjustments.?, "[350,0,900,1000] -> [350,0,1000,1000]") != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, res.normalized_json.?, .{});
    defer parsed.deinit();
    const cd = parsed.value.object.get("compositional_deconstruction").?.object;

    // Keep-only element was moved out of `elements` into `background`!
    const bg = cd.get("background").?.string;
    try std.testing.expect(std.mem.find(u8, bg, "existing skyscrapers unchanged from the source") != null);

    const elems = cd.get("elements").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), elems.len);

    // Storm clouds [0,0,400,1000]: 400 is >12% from 1000, stays [0,0,400,1000].
    const b0 = elems[0].object.get("bbox").?.array.items;
    try std.testing.expectEqual(@as(i64, 0), b0[0].integer);
    try std.testing.expectEqual(@as(i64, 400), b0[2].integer);

    // Rain-soaked skyscrapers [350,0,900,1000]: full-width & ends within 12% of bottom -> snapped to [350,0,1000,1000]!
    const b1 = elems[1].object.get("bbox").?.array.items;
    try std.testing.expectEqual(@as(i64, 350), b1[0].integer);
    try std.testing.expectEqual(@as(i64, 0), b1[1].integer);
    try std.testing.expectEqual(@as(i64, 1000), b1[2].integer);
    try std.testing.expectEqual(@as(i64, 1000), b1[3].integer);

    // Text caption [880,100,960,900]: NOT moved!
    const b2 = elems[2].object.get("bbox").?.array.items;
    try std.testing.expectEqual(@as(i64, 880), b2[0].integer);
    try std.testing.expectEqual(@as(i64, 100), b2[1].integer);
    try std.testing.expectEqual(@as(i64, 960), b2[2].integer);
    try std.testing.expectEqual(@as(i64, 900), b2[3].integer);

    // Non-full-width obj caption plaque [880,100,960,900]: NOT moved!
    const b3 = elems[3].object.get("bbox").?.array.items;
    try std.testing.expectEqual(@as(i64, 880), b3[0].integer);
    try std.testing.expectEqual(@as(i64, 100), b3[1].integer);
    try std.testing.expectEqual(@as(i64, 960), b3[2].integer);
    try std.testing.expectEqual(@as(i64, 900), b3[3].integer);

    // 2. Same check does NOT mutate when `has_region == true` or `is_edit == false`.
    var res_reg = try ideo_lint.lintAndNormalizeForOp(gpa, before_json, true, .{ .is_edit = true, .has_region = true });
    defer res_reg.deinit(gpa);
    try std.testing.expect(res_reg.adjustments == null);

    // 3. Full-height element stopping within 12% of left/right snaps to 0..1000.
    try std.testing.expectEqual([4]u32{ 0, 0, 1000, 1000 }, ideo_lint.snapEdgeSpanningBbox(.{ 0, 80, 1000, 910 }));
    // Caption `[880,100,960,900]` is untouched by `snapEdgeSpanningBbox`.
    try std.testing.expectEqual([4]u32{ 880, 100, 960, 900 }, ideo_lint.snapEdgeSpanningBbox(.{ 880, 100, 960, 900 }));
}

test "imagine #128: plain text prompt for Ideogram routes through prompt writer in one call with no refusal and applies edit check" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const src_png = try makeNightCityPng(gpa, false, false);
    defer gpa.free(src_png);
    const src_b64 = try encodeB64(gpa, src_png);
    defer gpa.free(src_b64);

    var caps = try makeIdeogramCaps(gpa);
    defer caps.deinit(gpa);

    // Check built-in Ideogram edit guide carries the `#128` rules.
    var g_edit = try guides.resolveGuideForModel(gpa, io, null, &caps, "ideogram-4.6", true);
    defer g_edit.deinit();
    try std.testing.expect(std.mem.find(u8, g_edit.doc.body, "Box ONLY what changes") != null);
    try std.testing.expect(std.mem.find(u8, g_edit.doc.body, "NEVER put a bbox around parts that stay unchanged") != null);
    try std.testing.expect(std.mem.find(u8, g_edit.doc.body, "cover the whole picture") != null);

    // Writer returns an edit JSON with an unchanged skyscraper box AND a near-edge storm box ->
    // BOTH the writer path AND hand-written path run the exact same check and report adjustments!
    const writer_reply =
        \\{"prompt":{"high_level_description":"Night city in a violent storm","style_description":{"aesthetics":"cinematic","lighting":"storm lightning","photo":"35mm night photo","medium":"photograph","color_palette":["#0B1020","#DCE8FF"]},"compositional_deconstruction":{"background":"night city","elements":[{"type":"obj","bbox":[0,0,400,1000],"desc":"violent storm clouds and lightning"},{"type":"obj","bbox":[350,0,900,1000],"desc":"existing skyscrapers unchanged from the source"}]}},"aspect":"1:1"}
    ;
    var mock: v1.MockBackend = .{
        .gpa = gpa,
        .png_b64 = src_b64,
        .complete_reply = writer_reply,
    };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-128-plain", "base.png", src_png);

    var ctx: v1.ToolContext = .{
        .io = io,
        .session_id = "s-128-plain",
        .taste_dir = "/tmp",
        .caps = &caps,
        .backend = mock.backend(),
    };
    defer ctx.deinit(gpa);

    // Plain-text `prompt` (does not start with `{`) -> NO refusal, 1 writer call, 1 image call!
    var out = try v1.execute(gpa, &ctx, "edit_image",
        \\{"sources":["0"],"model":"ideogram-4.6","prompt":"change the weather to a violent storm"}
    );
    defer out.deinit(gpa);

    try std.testing.expectEqual(@as(i32, 0), out.exit_code);
    try std.testing.expectEqual(@as(u32, 1), mock.complete_calls);
    try std.testing.expectEqual(@as(u32, 1), mock.image_calls);
    try std.testing.expect(std.mem.find(u8, out.output, "Ideogram edit check:") != null);
    try std.testing.expect(std.mem.find(u8, out.output, "removed bbox from unchanged element") != null);
    // Outbound GPU request MUST NOT contain `[350,0,900,1000]`.
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "350,0,900,1000") == null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "existing skyscrapers unchanged from the source") != null);

    // Hand-written JSON passed directly to `edit_image` skips writer (0 new complete_calls)
    // yet runs the EXACT same edit check and reports what changed in the tool result!
    var out_hand = try v1.execute(gpa, &ctx, "edit_image",
        \\{"sources":["0"],"model":"ideogram-4.6","prompt":"{\"high_level_description\":\"Night storm\",\"style_description\":{\"aesthetics\":\"cinematic\",\"lighting\":\"lightning\",\"photo\":\"35mm\",\"medium\":\"photograph\",\"color_palette\":[\"#0B1020\"]},\"compositional_deconstruction\":{\"background\":\"night\",\"elements\":[{\"type\":\"obj\",\"bbox\":[350,0,900,1000],\"desc\":\"rain-soaked skyscrapers lit by lightning\"}]}}"}
    );
    defer out_hand.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), out_hand.exit_code);
    try std.testing.expectEqual(@as(u32, 1), mock.complete_calls);
    try std.testing.expectEqual(@as(u32, 2), mock.image_calls);
    try std.testing.expect(std.mem.find(u8, out_hand.output, "[350,0,900,1000] -> [350,0,1000,1000]") != null);
    try std.testing.expect(std.mem.find(u8, mock.last_image_body.?, "350,0,1000,1000") != null);
}

test "imagine #128: pixel 4-edge check catches black bottom band despite VLM accept, passes fixed edit, dark sky, and requested border" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const src_city = try makeNightCityPng(gpa, false, false);
    defer gpa.free(src_city);
    const bad_city = try makeNightCityPng(gpa, true, false); // bottom 12% black!
    defer gpa.free(bad_city);
    const good_city = try makeNightCityPng(gpa, false, false); // buildings intact to bottom!
    defer gpa.free(good_city);
    const bordered_city = try makeNightCityPng(gpa, false, true); // black border on all 4 edges!
    defer gpa.free(bordered_city);

    // 1. Direct pixel check: bottom black band detected, top already-dark sky NOT flagged!
    const rep_bad = try edge_check.checkEditEdgesPng(gpa, src_city, bad_city, "change the weather to a violent storm", &.{});
    try std.testing.expectEqual(@as(usize, 1), rep_bad.count);
    try std.testing.expectEqual(edge_check.Edge.bottom, rep_bad.slice()[0].edge);

    // 2. Direct pixel check: fixed city (buildings preserved to bottom) -> 0 defects!
    const rep_good = try edge_check.checkEditEdgesPng(gpa, src_city, good_city, "change the weather to a violent storm", &.{});
    try std.testing.expectEqual(@as(usize, 0), rep_good.count);

    // 3. Direct pixel check: user asked for a black border -> 0 defects!
    const rep_border = try edge_check.checkEditEdgesPng(gpa, src_city, bordered_city, "add a black border around the night city photo", &.{});
    try std.testing.expect(rep_border.border_requested);
    try std.testing.expectEqual(@as(usize, 0), rep_border.count);

    // 4. End-to-end `audit_image` in edit mode: VLM falsely accepts ("City composition preserved"),
    //    yet pixel edge check overrides to `accepted = false` with `edge_loss` and prevents `kept`!
    var caps = try makeIdeogramCaps(gpa);
    defer caps.deinit(gpa);
    const bad_b64 = try encodeB64(gpa, bad_city);
    defer gpa.free(bad_b64);

    const vlm_accept =
        \\{"accepted":true,"verdicts":[{"id":"c1","pass":true,"note":"City composition preserved"}],"summary":"City composition preserved","recommended_op":"accept"}
    ;
    var mock: v1.MockBackend = .{
        .gpa = gpa,
        .png_b64 = bad_b64,
        .complete_reply = vlm_accept,
    };
    defer mock.deinit();
    try mock.backend().putArtifact(gpa, "s-128-audit", "base.png", src_city);
    const iter1_meta = try std.json.Stringify.valueAlloc(gpa, dstore.VersionRecord{
        .v = 1,
        .n = 1,
        .op = "edit",
        .parents = &.{"0"},
        .model = "ideogram-4.6",
        .w = 64,
        .h = 64,
        .status = "candidate",
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(iter1_meta);
    _ = try art.saveIteration(gpa, mock.backend(), "s-128-audit", 1, bad_city, iter1_meta);

    var ctx: v1.ToolContext = .{
        .io = io,
        .session_id = "s-128-audit",
        .taste_dir = "/tmp",
        .caps = &caps,
        .backend = mock.backend(),
    };
    defer ctx.deinit(gpa);
    try ctx.tracker.recordFull(gpa, .{
        .n = 1,
        .prompt = "storm",
        .seed = 42,
        .width = 64,
        .height = 64,
        .parent_iter = 0,
        .depth = 1,
    });

    var r_bad = try director.execute(gpa, &ctx, "audit_image",
        \\{"source":"1","mode":"edit","request":"change the weather to a violent storm","checklist":["City composition preserved"]}
    );
    defer r_bad.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_bad.exit_code);
    try std.testing.expect(std.mem.find(u8, r_bad.output, "\"accepted\":false") != null);
    try std.testing.expect(std.mem.find(u8, r_bad.output, "\"edge_loss\"") != null);
    try std.testing.expect(std.mem.find(u8, r_bad.output, "bottom edge band") != null);
    try std.testing.expect(std.mem.find(u8, r_bad.output, "\"recommended_op\":\"edit\"") != null);

    // Candidate 1 MUST NOT have been promoted to `kept`.
    var ver1 = (try dstore.loadVersionRecord(gpa, mock.backend(), "s-128-audit", 1)).?;
    defer ver1.deinit();
    try std.testing.expectEqualStrings("candidate", ver1.record.status);

    // 5. Same edit audit on `good_city` (iter 2) passes cleanly (`accepted: true`)!
    const iter2_meta = try std.json.Stringify.valueAlloc(gpa, dstore.VersionRecord{
        .v = 1,
        .n = 2,
        .op = "edit",
        .parents = &.{"0"},
        .model = "ideogram-4.6",
        .w = 64,
        .h = 64,
        .status = "candidate",
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(iter2_meta);
    _ = try art.saveIteration(gpa, mock.backend(), "s-128-audit", 2, good_city, iter2_meta);
    try ctx.tracker.recordFull(gpa, .{
        .n = 2,
        .prompt = "storm fixed",
        .seed = 42,
        .width = 64,
        .height = 64,
        .parent_iter = 0,
        .depth = 1,
    });

    var r_good = try director.execute(gpa, &ctx, "audit_image",
        \\{"source":"2","mode":"edit","request":"change the weather to a violent storm","checklist":["City composition preserved"]}
    );
    defer r_good.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_good.exit_code);
    try std.testing.expect(std.mem.find(u8, r_good.output, "\"accepted\":true") != null);
    try std.testing.expect(std.mem.find(u8, r_good.output, "edge_loss") == null);
}
