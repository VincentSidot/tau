//! Neutrino Unified AI Daemon (`:13703`) model catalog discovery (`GET /v1/models`)
//! and explicit lifecycle control (`POST /v1/models/load`, `POST /v1/models/unload`, `#27`).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("root.zig");
const live_metrics = @import("live_metrics.zig");
const wire = protocol.wire;

const Allocator = std.mem.Allocator;

/// Arena-owned list of configured LLM presets returned by `listModels`.
pub const OwnedModelList = struct {
    arena: std.heap.ArenaAllocator,
    active_model: []const u8 = "none",
    models: []protocol.ModelInfo = &.{},

    /// Releases all parsed strings and slice storage.
    pub fn deinit(self: *OwnedModelList) void {
        self.arena.deinit();
    }
};

/// Parses a Neutrino/OpenAI `GET /v1/models` JSON payload into an arena-owned `OwnedModelList`.
pub fn parseModelsJson(gpa: Allocator, raw: []const u8) llm.Error!OwnedModelList {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return error.HttpError;
    if (parsed.value != .object) return error.HttpError;
    const data_val = parsed.value.object.get("data") orelse return .{ .arena = arena };
    if (data_val != .array) return error.HttpError;

    var list: std.ArrayList(protocol.ModelInfo) = .empty;
    errdefer list.deinit(a);
    var active_model: []const u8 = "none";

    for (data_val.array.items) |item| {
        if (item != .object) continue;
        const obj = item.object;
        const id_v = obj.get("id") orelse continue;
        if (id_v != .string or id_v.string.len == 0) continue;
        const id = try a.dupe(u8, id_v.string);

        const arch: []const u8 = if (obj.get("architecture")) |v| (if (v == .string) try a.dupe(u8, v.string) else "") else "";
        const desc: []const u8 = if (obj.get("description")) |v| (if (v == .string) try a.dupe(u8, v.string) else "") else "";
        const max_len: u64 = if (obj.get("max_model_len")) |v| parseU64Val(v) else 0;
        const vram: u64 = if (obj.get("vram_mib")) |v| parseU64Val(v) else 0;

        var vision = false;
        if (obj.get("capabilities")) |cv| {
            if (cv == .object) {
                if (cv.object.get("vision")) |vv| {
                    if (vv == .bool) vision = vv.bool;
                }
            }
        }

        var status: protocol.ModelStatus = .unloaded;
        if (obj.get("status")) |sv| {
            switch (sv) {
                .string => |s| status = protocol.ModelStatus.parse(s),
                .object => |so| {
                    if (so.get("value")) |vv| {
                        if (vv == .string) status = protocol.ModelStatus.parse(vv.string);
                    }
                },
                else => {},
            }
        }
        if (status == .loaded) active_model = id;

        try list.append(a, .{
            .id = id,
            .architecture = arch,
            .max_model_len = max_len,
            .vision = vision,
            .status = status,
            .vram_mib = vram,
            .description = desc,
        });
    }

    return .{
        .arena = arena,
        .active_model = active_model,
        .models = try list.toOwnedSlice(a),
    };
}

/// Calls `GET /v1/models` against `base_url` without triggering autoload.
pub fn listModels(io: std.Io, base_url: []const u8, gpa: Allocator) llm.Error!OwnedModelList {
    const raw = try requestStatusAware(io, base_url, gpa, "GET", "/v1/models", null, 512 * 1024, null);
    defer gpa.free(raw);
    return parseModelsJson(gpa, raw);
}

/// Calls `GET /v1/models` with an explicit socket timeout (`timeout_ms`, e.g. 2000 ms)
/// and returns the raw JSON response body (never loads a model, `#57.1`).
pub fn fetchModelsRaw(io: std.Io, base_url: []const u8, gpa: Allocator, timeout_ms: u32) llm.Error![]u8 {
    return requestStatusAware(io, base_url, gpa, "GET", "/v1/models", null, 512 * 1024, timeout_ms);
}

/// Extracts `data[] | select(.id == model_id) | .defaults` from a Neutrino `GET /v1/models`
/// payload and returns the exact `"advised"` JSON object required by `#52` / `#57.1`.
/// Preserves `defaults` unchanged (including unknown keys and exact `0` numbers).
/// Returns `{"available":false}` when the model is absent or has no `defaults` object.
pub fn extractModelAdvisedJson(gpa: Allocator, raw_models_json: []const u8, model_id: []const u8) Allocator.Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Parse with `parse_numbers = false` so every numeric literal (`0`, `1`, `0.95`, `20`, `13312`)
    // stays `.number_string` and round-trips byte-for-byte without float formatting drift.
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw_models_json, .{
        .parse_numbers = false,
    }) catch return gpa.dupe(u8, "{\"available\":false}");
    if (parsed.value != .object) return gpa.dupe(u8, "{\"available\":false}");
    const data_val = parsed.value.object.get("data") orelse return gpa.dupe(u8, "{\"available\":false}");
    if (data_val != .array) return gpa.dupe(u8, "{\"available\":false}");

    var defaults_val: ?std.json.Value = null;
    for (data_val.array.items) |item| {
        if (item != .object) continue;
        const id_v = item.object.get("id") orelse continue;
        if (id_v != .string or !std.mem.eql(u8, id_v.string, model_id)) continue;
        if (item.object.get("defaults")) |dv| {
            if (dv == .object) defaults_val = dv;
        }
        break;
    }
    const def_val = defaults_val orelse return gpa.dupe(u8, "{\"available\":false}");
    const def_obj = def_val.object;

    const effort_opt: ?[]const u8 = if (def_obj.get("reasoning_effort")) |ev|
        (if (ev == .string) ev.string else null)
    else
        null;
    const is_off = if (effort_opt) |e| std.ascii.eqlIgnoreCase(e, "off") else false;

    var samp_obj: ?std.json.ObjectMap = null;
    if (def_obj.get("sampling")) |sv| {
        if (sv == .object) {
            const pref_key = if (is_off) "non_thinking" else "thinking";
            const fall_key = if (is_off) "thinking" else "non_thinking";
            if (sv.object.get(pref_key)) |pv| {
                if (pv == .object) samp_obj = pv.object;
            }
            if (samp_obj == null) {
                if (sv.object.get(fall_key)) |fv| {
                    if (fv == .object) samp_obj = fv.object;
                }
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"available\":true,\"reasoning_effort\":");
    if (effort_opt) |eff| {
        try protocol.appendJsonString(gpa, &out, eff);
    } else {
        try out.appendSlice(gpa, "null");
    }
    try appendSamplingField(gpa, &out, samp_obj, "temperature");
    try appendSamplingField(gpa, &out, samp_obj, "top_p");
    try appendSamplingField(gpa, &out, samp_obj, "top_k");
    try appendSamplingField(gpa, &out, samp_obj, "min_p");

    try out.appendSlice(gpa, ",\"max_tokens\":");
    const mt_val: ?std.json.Value = blk: {
        if (samp_obj) |so| {
            if (so.get("max_tokens")) |v| break :blk v;
        }
        break :blk def_obj.get("max_tokens");
    };
    try appendRawNumberOrNull(gpa, &out, mt_val);

    try out.appendSlice(gpa, ",\"defaults\":");
    const raw_def = try std.json.Stringify.valueAlloc(gpa, def_val, .{});
    defer gpa.free(raw_def);
    try out.appendSlice(gpa, raw_def);
    try out.append(gpa, '}');
    return out.toOwnedSlice(gpa);
}

fn appendSamplingField(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    samp_obj: ?std.json.ObjectMap,
    key: []const u8,
) Allocator.Error!void {
    try out.print(gpa, ",\"{s}\":", .{key});
    const v = if (samp_obj) |so| so.get(key) else null;
    try appendRawNumberOrNull(gpa, out, v);
}

fn appendRawNumberOrNull(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    val_opt: ?std.json.Value,
) Allocator.Error!void {
    const v = val_opt orelse {
        try out.appendSlice(gpa, "null");
        return;
    };
    switch (v) {
        .number_string => |ns| try out.appendSlice(gpa, ns),
        .integer => |n| try out.print(gpa, "{d}", .{n}),
        .float => |f| try out.print(gpa, "{d}", .{f}),
        else => try out.appendSlice(gpa, "null"),
    }
}

/// Calls `POST /v1/models/load` (`{"model": "<id>"}`) to hot-swap the active LLM.
pub fn loadModel(io: std.Io, base_url: []const u8, gpa: Allocator, model_id: []const u8) llm.Error!void {
    const body = std.json.Stringify.valueAlloc(gpa, .{ .model = model_id }, .{}) catch return error.OutOfMemory;
    defer gpa.free(body);
    const resp = try requestStatusAware(io, base_url, gpa, "POST", "/v1/models/load", body, 64 * 1024, null);
    gpa.free(resp);
}

/// Calls `POST /v1/models/unload` to reclaim LLM VRAM (`force=true` cancels active generation first).
pub fn unloadModel(io: std.Io, base_url: []const u8, gpa: Allocator, model_opt: ?[]const u8, force: bool) llm.Error!void {
    const Payload = struct {
        model: ?[]const u8 = null,
        force: bool = false,
    };
    const body = std.json.Stringify.valueAlloc(
        gpa,
        Payload{ .model = model_opt, .force = force },
        .{ .emit_null_optional_fields = false },
    ) catch return error.OutOfMemory;
    defer gpa.free(body);
    const resp = try requestStatusAware(io, base_url, gpa, "POST", "/v1/models/unload", body, 64 * 1024, null);
    gpa.free(resp);
}

fn requestStatusAware(
    io: std.Io,
    base_url: []const u8,
    gpa: Allocator,
    method: []const u8,
    path: []const u8,
    body_opt: ?[]const u8,
    max_resp: usize,
    timeout_ms: ?u32,
) llm.Error![]u8 {
    const hp = protocol.parseHostPort(base_url) catch return error.InvalidUrl;
    const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return error.ConnectionFailed;
    defer stream.close(io);
    if (timeout_ms) |tms| live_metrics.setSocketTimeout(stream.socket.handle, tms);

    var wbuf: [2048]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var hdr_buf: [512]u8 = undefined;
    const hdr = if (body_opt) |b|
        std.mem.print(
            &hdr_buf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port, b.len },
        ) catch return error.IoFailed
    else
        std.mem.print(
            &hdr_buf,
            "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
            .{ method, path, hp.host, hp.port },
        ) catch return error.IoFailed;
    sw.interface.writeAll(hdr) catch return error.IoFailed;
    if (body_opt) |b| sw.interface.writeAll(b) catch return error.IoFailed;
    sw.interface.flush() catch return error.IoFailed;

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const status_line = wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer gpa.free(status_line);
    const status = wire.parseHttpStatus(status_line) orelse return error.HttpError;

    var is_chunked = false;
    var content_length: ?usize = null;
    while (true) {
        const hline = wire.readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(hline);
        if (hline.len == 0) break;
        if (wire.isChunkedHeaderLine(hline)) {
            is_chunked = true;
        } else if (std.ascii.startsWithIgnoreCase(hline, "content-length:")) {
            const val = std.mem.trim(u8, hline["content-length:".len..], " \t");
            content_length = std.fmt.parseInt(usize, val, 10) catch null;
        }
    }

    if (status == 503) return error.ModelUnloaded;
    if (status == 409) return error.ModelBusy;
    if (status == 404) return error.ModelNotFound;
    if (status < 200 or status >= 300) return error.HttpError;

    if (content_length) |len| {
        if (len > max_resp) return error.IoFailed;
        const out = try gpa.alloc(u8, len);
        errdefer gpa.free(out);
        if (len > 0) sr.interface.readSliceAll(out) catch return error.IoFailed;
        return out;
    }
    if (is_chunked) {
        return wire.readChunkedStreamAlloc(gpa, &sr.interface, max_resp) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
    }
    return sr.interface.allocRemaining(gpa, .limited(max_resp)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
}

fn parseU64Val(v: std.json.Value) u64 {
    return switch (v) {
        .integer => |n| if (n > 0) @intCast(n) else 0,
        .float => |f| if (f > 0) @intFromFloat(f) else 0,
        else => 0,
    };
}

test "parseModelsJson decodes Neutrino presets, status object, vision capability, and unloaded state" {
    const gpa = std.testing.allocator;
    const raw =
        \\{"object":"list","data":[
        \\  {"id":"nemochonk-nano-95b-a7b","source":"preset","architecture":"mistral5-moe","max_model_len":1048576,"capabilities":{"vision":true},"description":"95B A7B MXFP4","vram_mib":13500,"status":{"value":"loaded"}},
        \\  {"id":"qwen4-35b-a3b","source":"preset","architecture":"qwen4-moe","max_model_len":262144,"capabilities":{"vision":true},"description":"35B A3B fast","status":{"value":"unloaded"}}
        \\]}
    ;
    var parsed = try parseModelsJson(gpa, raw);
    defer parsed.deinit();

    try std.testing.expectEqualStrings("nemochonk-nano-95b-a7b", parsed.active_model);
    try std.testing.expectEqual(@as(usize, 2), parsed.models.len);
    try std.testing.expectEqual(protocol.ModelStatus.loaded, parsed.models[0].status);
    try std.testing.expectEqual(@as(u64, 13500), parsed.models[0].vram_mib);
    try std.testing.expectEqual(@as(u64, 1048576), parsed.models[0].max_model_len);
    try std.testing.expect(parsed.models[0].vision);
    try std.testing.expectEqual(protocol.ModelStatus.unloaded, parsed.models[1].status);
    try std.testing.expectEqualStrings("qwen4-35b-a3b", parsed.models[1].id);

    // Unloaded daemon returns active_model = "none".
    const unloaded_raw =
        \\{"object":"list","data":[{"id":"qwen4-35b-a3b","status":{"value":"unloaded"}}]}
    ;
    var u = try parseModelsJson(gpa, unloaded_raw);
    defer u.deinit();
    try std.testing.expectEqualStrings("none", u.active_model);
    try std.testing.expectEqual(protocol.ModelStatus.unloaded, u.models[0].status);
}
