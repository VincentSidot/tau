//! Unit tests for daemon-owned `~/.config/tau/image-loras.zon` & `/image-loras*` CRUD (`#69`),
//! using a verbatim fixture from the live Neutrino `GET /v1/images/loras` catalogue.

const std = @import("std");
const daemon_mod = @import("root.zig");
const test_http = @import("test_http.zig");

/// Verbatim subset of the live Neutrino `/v1/images/loras` catalogue (fitting + non-fitting + spaces + multi-slash).
const live_neutrino_loras: []const u8 =
    \\{
    \\  "loras": [
    \\    {
    \\      "id": "qwen21/NSFW Qwen by TheseAlpacas V2",
    \\      "title": "NSFW Qwen by TheseAlpacas V2",
    \\      "file": "/data/comfy/loras/qwen21/NSFW Qwen by TheseAlpacas V2.safetensors",
    \\      "trained_as": "NSFW Qwen Lora V2_copy",
    \\      "models": ["qwen-image-2.1-turbo"],
    \\      "trained_on": "qwen_image_2",
    \\      "rank": 16,
    \\      "size_mib": 77,
    \\      "vram_mib": 76,
    \\      "triggers": ["nsfw_qwen_lora"],
    \\      "strength": {"default": 1.0, "min": 0.0, "max": 1.5},
    \\      "thumbnail": false,
    \\      "note": null
    \\    },
    \\    {
    \\      "id": "qwen21/grainscape_qwen21",
    \\      "title": "grainscape_qwen21",
    \\      "models": ["qwen-image-2.1-turbo"],
    \\      "trained_on": "qwen_image_2",
    \\      "rank": 16,
    \\      "size_mib": 144,
    \\      "vram_mib": 90,
    \\      "triggers": ["grainscape_look"],
    \\      "strength": {"default": 0.85, "min": 0.0, "max": 1.5},
    \\      "thumbnail": false,
    \\      "note": null
    \\    },
    \\    {
    \\      "id": "MOSS/character/amy/0_MEILLEUR__amy_s130_r8_4e-4_1950vues",
    \\      "title": "amy_v1_asd",
    \\      "models": [],
    \\      "trained_on": "MOSS-Image/lora",
    \\      "rank": 8,
    \\      "size_mib": 36,
    \\      "vram_mib": 0,
    \\      "triggers": [],
    \\      "strength": {"default": 1.0, "min": 0.0, "max": 1.5},
    \\      "thumbnail": true,
    \\      "note": null
    \\    }
    \\  ]
    \\}
;

test "daemon #69: opt-in empty default, ?all=1 catalogue, encoded & raw slash IDs, models fits validation, missing file, hot-reload, DELETE" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const cfg_dir = try gpa.print("{s}/cfg", .{tmp_abs});
    defer gpa.free(cfg_dir);

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .global_config_dir = cfg_dir,
        .image_loras_json_override = live_neutrino_loras,
    });
    defer d.deinit();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DCtx = struct {
        d: *daemon_mod.Daemon,
        fn serve(self: @This()) void {
            for (0..10) |_| _ = self.d.serveOne();
        }
    };
    const th = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d }});
    var joined = false;
    defer if (!joined) th.join();

    // 1. With no file: GET /image-loras is empty; ?all=1 has all 3 Neutrino items with offered=false, fits, trained_on, size_mib.
    const r_empty = try test_http.get(gpa, io, ua, "/image-loras");
    defer gpa.free(r_empty);
    const r_all0 = try test_http.get(gpa, io, ua, "/image-loras?all=1");
    defer gpa.free(r_all0);

    // 2. PUT with unencoded slash ID -> offers grainscape with custom title, triggers, strength, about, by_itself.
    const r_put1 = try test_http.request(
        gpa,
        io,
        ua,
        "PUT",
        "/image-loras/qwen21/grainscape_qwen21",
        "application/json",
        "{\"offered\":true,\"title\":\"Film Grain\",\"models\":[\"qwen-image-2.1-turbo\"],\"triggers\":[\"custom_grain\"],\"strength\":0.75,\"about\":\"Analog 35mm film grain\",\"by_itself\":true}",
    );
    defer gpa.free(r_put1);

    // 3. PUT with encoded slash + spaces ID -> offers second LoRA with by_itself=false.
    const r_put2 = try test_http.request(
        gpa,
        io,
        ua,
        "PUT",
        "/image-loras/qwen21%2FNSFW%20Qwen%20by%20TheseAlpacas%20V2",
        "application/json",
        "{\"offered\":true,\"title\":\"Style Two\",\"strength\":0.6,\"by_itself\":false}",
    );
    defer gpa.free(r_put2);

    // 4. PUT asking for a model that does NOT fit -> 400 naming fitting models!
    const r_bad_model = try test_http.request(
        gpa,
        io,
        ua,
        "PUT",
        "/image-loras/qwen21/grainscape_qwen21",
        "application/json",
        "{\"models\":[\"ideogram-4.6\"]}",
    );
    defer gpa.free(r_bad_model);

    // 5. PUT an offered LoRA whose file is NOT in Neutrino (simulating removed file) -> leaves offered list, stays in ?all=1 with missing:true!
    const r_put_gone = try test_http.request(
        gpa,
        io,
        ua,
        "PUT",
        "/image-loras/qwen21/removed_lora",
        "application/json",
        "{\"offered\":true,\"title\":\"Old Removed\"}",
    );
    defer gpa.free(r_put_gone);

    // 6. GET /image-loras (offered only: 2 items, NOT removed_lora, NOT MOSS) & ?all=1 (4 items including missing:true).
    const r_offered = try test_http.get(gpa, io, ua, "/image-loras");
    defer gpa.free(r_offered);
    const r_all1 = try test_http.get(gpa, io, ua, "/image-loras?all=1");
    defer gpa.free(r_all1);

    // 7. DELETE /image-loras/:id forgets choice.
    const r_del = try test_http.request(gpa, io, ua, "DELETE", "/image-loras/qwen21/removed_lora", null, null);
    defer gpa.free(r_del);

    // 8. Hand-edit image-loras.zon directly on disk -> reloaded on next GET without restart!
    const zon_path = try gpa.print("{s}/image-loras.zon", .{cfg_dir});
    defer gpa.free(zon_path);
    const zon_on_disk = try std.Io.Dir.cwd().readFileAlloc(io, zon_path, gpa, .limited(65536));
    defer gpa.free(zon_on_disk);
    // Verify warning comment at top of generated ZON file (`#69.3`).
    try std.testing.expect(std.mem.find(u8, zon_on_disk, "may discard hand-written comments") != null);

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = zon_path,
        .data =
        \\.{
        \\    .loras = .{
        \\        .{
        \\            .id = "qwen21/grainscape_qwen21",
        \\            .offered = true,
        \\            .title = "Hand Edited Title",
        \\            .by_itself = false,
        \\        },
        \\    },
        \\}
        ,
    });
    const r_hot = try test_http.get(gpa, io, ua, "/image-loras");
    defer gpa.free(r_hot);

    th.join();
    joined = true;

    // Assertions:
    try std.testing.expectEqualStrings("{\"loras\":[]}", test_http.bodyOf(r_empty).?);

    const all0_body = test_http.bodyOf(r_all0).?;
    try std.testing.expect(std.mem.find(u8, all0_body, "\"offered\":false") != null);
    try std.testing.expect(std.mem.find(u8, all0_body, "\"fits\":[\"qwen-image-2.1-turbo\"]") != null);
    try std.testing.expect(std.mem.find(u8, all0_body, "\"fits\":[]") != null);
    try std.testing.expect(std.mem.find(u8, all0_body, "\"trained_on\":\"MOSS-Image/lora\"") != null);
    try std.testing.expect(std.mem.find(u8, all0_body, "\"size_mib\":36") != null);
    // `#75`: `?all=1` carries `file` and `trained_as` when Neutrino sends them, and omits them when absent!
    try std.testing.expect(std.mem.find(u8, all0_body, "\"file\":\"/data/comfy/loras/qwen21/NSFW Qwen by TheseAlpacas V2.safetensors\"") != null);
    try std.testing.expect(std.mem.find(u8, all0_body, "\"trained_as\":\"NSFW Qwen Lora V2_copy\"") != null);
    // Verify older-Neutrino entry (`grainscape_qwen21`, no `file`/`trained_as`) omits both keys cleanly.
    var all0_parsed = try std.json.parseFromSlice(std.json.Value, gpa, all0_body, .{});
    defer all0_parsed.deinit();
    for (all0_parsed.value.object.get("loras").?.array.items) |it| {
        if (std.mem.eql(u8, it.object.get("id").?.string, "qwen21/grainscape_qwen21")) {
            try std.testing.expect(it.object.get("file") == null);
            try std.testing.expect(it.object.get("trained_as") == null);
        }
    }

    try std.testing.expect(std.mem.find(u8, r_put1, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_put2, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_bad_model, "400 Bad Request") != null);
    try std.testing.expect(std.mem.find(u8, r_bad_model, "qwen-image-2.1-turbo") != null);
    try std.testing.expect(std.mem.find(u8, r_put_gone, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_del, "200 OK") != null);

    const off_body = test_http.bodyOf(r_offered).?;
    try std.testing.expect(std.mem.find(u8, off_body, "\"title\":\"Film Grain\"") != null);
    try std.testing.expect(std.mem.find(u8, off_body, "\"triggers\":[\"custom_grain\"]") != null);
    try std.testing.expect(std.mem.find(u8, off_body, "\"default\":0.750") != null);
    try std.testing.expect(std.mem.find(u8, off_body, "\"about\":\"Analog 35mm film grain\"") != null);
    try std.testing.expect(std.mem.find(u8, off_body, "\"by_itself\":true") != null);
    try std.testing.expect(std.mem.find(u8, off_body, "\"title\":\"Style Two\"") != null);
    try std.testing.expect(std.mem.find(u8, off_body, "removed_lora") == null);
    try std.testing.expect(std.mem.find(u8, off_body, "MOSS/character") == null);
    // `#75`: `GET /image-loras` without `all` MUST NOT carry `file` or `trained_as`!
    try std.testing.expect(std.mem.find(u8, off_body, "\"file\"") == null);
    try std.testing.expect(std.mem.find(u8, off_body, "\"trained_as\"") == null);

    const all1_body = test_http.bodyOf(r_all1).?;
    try std.testing.expect(std.mem.find(u8, all1_body, "\"id\":\"qwen21/removed_lora\"") != null);
    try std.testing.expect(std.mem.find(u8, all1_body, "\"missing\":true") != null);

    const hot_body = test_http.bodyOf(r_hot).?;
    try std.testing.expect(std.mem.find(u8, hot_body, "\"title\":\"Hand Edited Title\"") != null);
    try std.testing.expect(std.mem.find(u8, hot_body, "Style Two") == null);
}

test "daemon #92: steps & guidance ranges CRUD, model limits 400, suggests pass-through, hand-edit recovery, legacy file compat" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const loras_with_suggests: []const u8 =
        \\{
        \\  "loras": [
        \\    {
        \\      "id": "qwen21/turbo_lora",
        \\      "title": "Turbo LoRA",
        \\      "models": ["qwen-image-2.1-turbo"],
        \\      "triggers": [],
        \\      "strength": {"default": 1.0, "min": 0.0, "max": 1.5},
        \\      "suggests": {"steps": {"min": 4, "max": 8, "usual": 4}, "guidance": {"min": 0, "max": 1, "usual": 0}}
        \\    }
        \\  ]
        \\}
    ;
    const caps_with_limits: []const u8 =
        \\{
        \\  "image": {
        \\    "models": [
        \\      {"id": "qwen-image-2.1-turbo", "steps": {"min": 1, "max": 50, "default": 8}, "guidance": {"min": 0.0, "max": 12.0, "default": 3.5}}
        \\    ]
        \\  }
        \\}
    ;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);
    const cfg_dir = try gpa.print("{s}/cfg", .{tmp_abs});
    defer gpa.free(cfg_dir);

    var d = try daemon_mod.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
        .global_config_dir = cfg_dir,
        .image_loras_json_override = loras_with_suggests,
        .image_caps_json_override = caps_with_limits,
    });
    defer d.deinit();

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    const DCtx = struct {
        d: *daemon_mod.Daemon,
        fn serve(self: @This()) void {
            for (0..12) |_| _ = self.d.serveOne();
        }
    };
    const th = try std.Thread.spawn(.{}, DCtx.serve, .{DCtx{ .d = &d }});
    var joined = false;
    defer if (!joined) th.join();

    // 1. GET ?all=1 passes through `suggests` WITHOUT auto-applying `steps`/`guidance`!
    const r_all = try test_http.get(gpa, io, ua, "/image-loras?all=1");
    defer gpa.free(r_all);
    const all_b = test_http.bodyOf(r_all).?;
    try std.testing.expect(std.mem.find(u8, all_b, "\"suggests\":") != null);
    var p_all = try std.json.parseFromSlice(std.json.Value, gpa, all_b, .{});
    defer p_all.deinit();
    const item0 = p_all.value.object.get("loras").?.array.items[0].object;
    try std.testing.expect(item0.get("steps") == null);
    try std.testing.expect(item0.get("guidance") == null);
    try std.testing.expect(item0.get("suggests") != null);

    // 2. PUT valid steps + guidance (and fixed min == max).
    const r_ok = try test_http.request(
        gpa,
        io,
        ua,
        "PUT",
        "/image-loras/qwen21/turbo_lora",
        "application/json",
        "{\"offered\":true,\"steps\":{\"min\":4,\"max\":8,\"usual\":4},\"guidance\":{\"min\":0,\"max\":0,\"usual\":0}}",
    );
    defer gpa.free(r_ok);
    try std.testing.expect(std.mem.find(u8, r_ok, "200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r_ok, "\"steps\":{\"min\":4,\"max\":8,\"usual\":4}") != null);
    try std.testing.expect(std.mem.find(u8, r_ok, "\"guidance\":{\"min\":0,\"max\":0,\"usual\":0}") != null);

    // 3. Invalid PUTs -> 400 (min > max, usual outside, beyond model limits for steps and guidance).
    const r_bad1 = try test_http.request(gpa, io, ua, "PUT", "/image-loras/qwen21/turbo_lora", "application/json", "{\"steps\":{\"min\":10,\"max\":4}}");
    defer gpa.free(r_bad1);
    try std.testing.expect(std.mem.find(u8, r_bad1, "400 Bad Request") != null);

    const r_bad2 = try test_http.request(gpa, io, ua, "PUT", "/image-loras/qwen21/turbo_lora", "application/json", "{\"steps\":{\"min\":4,\"max\":8,\"usual\":12}}");
    defer gpa.free(r_bad2);
    try std.testing.expect(std.mem.find(u8, r_bad2, "400 Bad Request") != null);

    const r_bad3 = try test_http.request(gpa, io, ua, "PUT", "/image-loras/qwen21/turbo_lora", "application/json", "{\"steps\":{\"min\":4,\"max\":60}}");
    defer gpa.free(r_bad3);
    try std.testing.expect(std.mem.find(u8, r_bad3, "400 Bad Request") != null);
    try std.testing.expect(std.mem.find(u8, r_bad3, "qwen-image-2.1-turbo") != null);

    const r_bad4 = try test_http.request(gpa, io, ua, "PUT", "/image-loras/qwen21/turbo_lora", "application/json", "{\"guidance\":{\"min\":0,\"max\":20}}");
    defer gpa.free(r_bad4);
    try std.testing.expect(std.mem.find(u8, r_bad4, "400 Bad Request") != null);

    // 4. `null` takes one away while keeping the other!
    const r_rm = try test_http.request(gpa, io, ua, "PUT", "/image-loras/qwen21/turbo_lora", "application/json", "{\"guidance\":null}");
    defer gpa.free(r_rm);
    try std.testing.expect(std.mem.find(u8, r_rm, "200 OK") != null);
    var p_rm = try std.json.parseFromSlice(std.json.Value, gpa, test_http.bodyOf(r_rm).?, .{});
    defer p_rm.deinit();
    try std.testing.expect(p_rm.value.object.get("steps") != null);
    try std.testing.expect(p_rm.value.object.get("guidance") == null);

    // 5. GET /image-loras returns persisted `steps` AND `suggests`.
    const r_get = try test_http.get(gpa, io, ua, "/image-loras");
    defer gpa.free(r_get);
    try std.testing.expect(std.mem.find(u8, r_get, "\"steps\":{\"min\":4,\"max\":8,\"usual\":4}") != null);
    try std.testing.expect(std.mem.find(u8, r_get, "\"suggests\":") != null);

    // 6. Hand-edit file with a wrong `steps` range and valid `guidance` -> LoRA stays usable, bad `steps` dropped with warning!
    const zon_path = try gpa.print("{s}/image-loras.zon", .{cfg_dir});
    defer gpa.free(zon_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = zon_path,
        .data =
        \\.{
        \\    .loras = .{
        \\        .{
        \\            .id = "qwen21/turbo_lora",
        \\            .offered = true,
        \\            .title = "Still Usable",
        \\            .steps = .{ .min = 12, .max = 4 },
        \\            .guidance = .{ .min = 0, .max = 1, .usual = 0 },
        \\        },
        \\    },
        \\}
        ,
    });
    const r_hand = try test_http.get(gpa, io, ua, "/image-loras");
    defer gpa.free(r_hand);
    var p_hand = try std.json.parseFromSlice(std.json.Value, gpa, test_http.bodyOf(r_hand).?, .{});
    defer p_hand.deinit();
    const h0 = p_hand.value.object.get("loras").?.array.items[0].object;
    try std.testing.expectEqualStrings("Still Usable", h0.get("title").?.string);
    try std.testing.expect(h0.get("steps") == null);
    try std.testing.expect(h0.get("guidance") != null);

    // 7. Hand-edit file with a negative `steps.min` -> LoRA STILL stays usable, bad `steps` dropped!
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = zon_path,
        .data =
        \\.{
        \\    .loras = .{
        \\        .{
        \\            .id = "qwen21/turbo_lora",
        \\            .offered = true,
        \\            .steps = .{ .min = -3, .max = 8 },
        \\        },
        \\    },
        \\}
        ,
    });
    const r_neg = try test_http.get(gpa, io, ua, "/image-loras");
    defer gpa.free(r_neg);
    var p_neg = try std.json.parseFromSlice(std.json.Value, gpa, test_http.bodyOf(r_neg).?, .{});
    defer p_neg.deinit();
    try std.testing.expectEqual(@as(usize, 1), p_neg.value.object.get("loras").?.array.items.len);
    try std.testing.expect(p_neg.value.object.get("loras").?.array.items[0].object.get("steps") == null);

    // 8. Legacy pre-#92 ZON file (no steps/guidance fields at all) reads cleanly as-is!
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = zon_path,
        .data =
        \\.{
        \\    .loras = .{
        \\        .{
        \\            .id = "qwen21/turbo_lora",
        \\            .offered = true,
        \\            .title = "Legacy Entry",
        \\            .by_itself = false,
        \\        },
        \\    },
        \\}
        ,
    });
    const r_leg = try test_http.get(gpa, io, ua, "/image-loras");
    defer gpa.free(r_leg);
    try std.testing.expect(std.mem.find(u8, r_leg, "\"title\":\"Legacy Entry\"") != null);

    // Consume 12th serveOne slot.
    const r_fin = try test_http.get(gpa, io, ua, "/image-loras");
    defer gpa.free(r_fin);
    th.join();
    joined = true;
}
