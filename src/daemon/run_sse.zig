//! Low-level SSE frame writers for `SessionRun.streamToWriter` (`#47`, `#100`).

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

fn flushWriter(writer: *std.Io.Writer, flushFn: ?*const fn (ctx: *anyopaque) anyerror!void, flush_ctx: ?*anyopaque) bool {
    writer.flush() catch return false;
    if (flushFn) |f| {
        f(flush_ctx orelse return false) catch return false;
    }
    return true;
}

/// Writes an `id: <seq>\ndata: <json>\n\n` SSE frame and flushes immediately.
pub fn writeSseFrame(
    writer: *std.Io.Writer,
    flushFn: ?*const fn (ctx: *anyopaque) anyerror!void,
    flush_ctx: ?*anyopaque,
    seq: u64,
    json: []const u8,
) bool {
    var id_buf: [32]u8 = undefined;
    const id_line = std.mem.print(&id_buf, "id: {d}\ndata: ", .{seq}) catch return false;
    writer.writeAll(id_line) catch return false;
    writer.writeAll(json) catch return false;
    writer.writeAll("\n\n") catch return false;
    return flushWriter(writer, flushFn, flush_ctx);
}

/// Writes a sequence-less `data: <json>\n\n` SSE frame (used for ephemeral `.progress` snapshots, `#100`).
pub fn writeSseDataOnly(
    writer: *std.Io.Writer,
    flushFn: ?*const fn (ctx: *anyopaque) anyerror!void,
    flush_ctx: ?*anyopaque,
    json: []const u8,
) bool {
    writer.writeAll("data: ") catch return false;
    writer.writeAll(json) catch return false;
    writer.writeAll("\n\n") catch return false;
    return flushWriter(writer, flushFn, flush_ctx);
}

/// Serializes and writes one coalesced `.delta` or `.reasoning` SSE frame.
pub fn writeSseTextEvent(
    gpa: Allocator,
    writer: *std.Io.Writer,
    flushFn: ?*const fn (ctx: *anyopaque) anyerror!void,
    flush_ctx: ?*anyopaque,
    seq: u64,
    kind: protocol.EventKind,
    text: []const u8,
) bool {
    const json = std.json.Stringify.valueAlloc(gpa, protocol.TurnEvent{
        .type = kind,
        .text = text,
    }, .{ .emit_null_optional_fields = false }) catch return false;
    defer gpa.free(json);
    return writeSseFrame(writer, flushFn, flush_ctx, seq, json);
}

/// Writes a `resync` SSE frame when a subscriber fell behind the bounded ring.
pub fn writeSseResync(
    writer: *std.Io.Writer,
    flushFn: ?*const fn (ctx: *anyopaque) anyerror!void,
    flush_ctx: ?*anyopaque,
) bool {
    writer.writeAll("data: {\"type\":\"resync\",\"message\":\"event ring overwritten; reload session state\"}\n\n") catch return false;
    return flushWriter(writer, flushFn, flush_ctx);
}

/// Writes a keepalive SSE comment (`: ping`).
pub fn writeSsePing(
    writer: *std.Io.Writer,
    flushFn: ?*const fn (ctx: *anyopaque) anyerror!void,
    flush_ctx: ?*anyopaque,
) bool {
    writer.writeAll(": ping\n\n") catch return false;
    return flushWriter(writer, flushFn, flush_ctx);
}

/// Completed `media:...` reference tracked per `(call_id, call_gen, image_idx)` so
/// cancelling mid-batch preserves finished pictures as a partial tool result (`#89`).
pub const CompletedImage = struct {
    call_id: []u8,
    call_gen: u32,
    image_idx: u32,
    media: []u8,

    /// Releases owned `call_id` and `media` buffers.
    pub fn deinit(self: *CompletedImage, gpa: Allocator) void {
        gpa.free(self.call_id);
        gpa.free(self.media);
    }
};

/// Records or updates a completed `media:...` reference in `list`.
pub fn recordCompletedImage(
    gpa: Allocator,
    list: *std.ArrayList(CompletedImage),
    call_id: []const u8,
    cur_gen: u32,
    image_idx: u32,
    media_ref: []const u8,
) void {
    for (list.items) |*ci| {
        if (ci.call_gen == cur_gen and ci.image_idx == image_idx and std.mem.eql(u8, ci.call_id, call_id)) {
            const dup = gpa.dupe(u8, media_ref) catch return;
            gpa.free(ci.media);
            ci.media = dup;
            return;
        }
    }
    const cid_dup = gpa.dupe(u8, call_id) catch return;
    const med_dup = gpa.dupe(u8, media_ref) catch {
        gpa.free(cid_dup);
        return;
    };
    list.append(gpa, .{
        .call_id = cid_dup,
        .call_gen = cur_gen,
        .image_idx = image_idx,
        .media = med_dup,
    }) catch {
        gpa.free(cid_dup);
        gpa.free(med_dup);
    };
}

/// Extracts and removes all completed `media:...` references matching `(call_id, cur_gen)`,
/// sorted by `image_idx` ascending (`#89`). Caller owns returned slice and strings.
pub fn takeCompletedImagesAlloc(
    list_gpa: Allocator,
    out_gpa: Allocator,
    list: *std.ArrayList(CompletedImage),
    call_id: []const u8,
    cur_gen: u32,
) Allocator.Error![][]u8 {
    var matched: std.ArrayList(CompletedImage) = .empty;
    defer {
        for (matched.items) |*ci| ci.deinit(list_gpa);
        matched.deinit(out_gpa);
    }
    var i: usize = 0;
    while (i < list.items.len) {
        const ci = list.items[i];
        if (ci.call_gen == cur_gen and std.mem.eql(u8, ci.call_id, call_id)) {
            try matched.append(out_gpa, list.orderedRemove(i));
        } else {
            i += 1;
        }
    }
    if (matched.items.len == 0) return &.{};
    std.mem.sort(CompletedImage, matched.items, {}, struct {
        fn lessThan(_: void, a: CompletedImage, b: CompletedImage) bool {
            return a.image_idx < b.image_idx;
        }
    }.lessThan);
    const out = try out_gpa.alloc([]u8, matched.items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| out_gpa.free(s);
        out_gpa.free(out);
    }
    for (matched.items) |ci| {
        out[filled] = try out_gpa.dupe(u8, ci.media);
        filled += 1;
    }
    return out;
}
