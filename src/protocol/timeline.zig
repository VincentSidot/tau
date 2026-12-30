//! Shared wire types for persisted step timelines (`#50`), enriched `TaskInfo`
//! actions (`#50`), and vault-aware cross-session search (`#51`).

const std = @import("std");

/// Canonical step category persisted on assistant/tool session nodes and emitted on tool SSE events (`#50`).
pub const StepKind = enum {
    think,
    read,
    search,
    edit,
    run,
    web,
    image,
    agent,
    ask,
    answer,
    other,

    /// Parses a lowercase step kind string, returning `null` if unknown.
    pub fn parse(raw: []const u8) ?StepKind {
        inline for (std.meta.tags(StepKind)) |tag| {
            if (std.ascii.eqlIgnoreCase(raw, @tagName(tag))) return tag;
        }
        return null;
    }
};

/// Polymorphic `step` JSON field on `TurnEvent`:
/// - `tool_start` / `tool_end` emit a `StepKind` string (`"read"`, `"edit"`, `#50`).
/// - `image_step` emits a 1-based denoising step integer (`4`, `#55`).
pub const StepValue = union(enum) {
    kind: StepKind,
    num: u32,

    /// Serializes `.kind` as a JSON string and `.num` as a JSON integer.
    pub fn jsonStringify(self: StepValue, jw: *std.json.Stringify) std.Io.Writer.Error!void {
        switch (self) {
            .kind => |k| try jw.write(@tagName(k)),
            .num => |n| try jw.write(n),
        }
    }

    /// Parses either a JSON string (`StepKind`) or JSON integer (`u32`).
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!StepValue {
        _ = allocator;
        _ = options;
        return switch (try source.next()) {
            .string, .allocated_string => |s| .{ .kind = StepKind.parse(s) orelse .other },
            .number, .allocated_number => |s| .{ .num = std.fmt.parseInt(u32, s, 10) catch 0 },
            else => error.UnexpectedToken,
        };
    }

    /// Parses from a `std.json.Value`.
    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) std.json.ParseFromValueError!StepValue {
        _ = allocator;
        _ = options;
        return switch (source) {
            .string => |s| .{ .kind = StepKind.parse(s) orelse .other },
            .integer => |n| .{ .num = if (n >= 0) @intCast(n) else 0 },
            else => error.UnexpectedToken,
        };
    }
};

/// Live denoising preview frame matching Neutrino `#171` (`{mime, w, h, b64}`, `#66`).
pub const ImagePreview = struct {
    mime: []const u8 = "image/png",
    w: u32 = 0,
    h: u32 = 0,
    b64: []const u8,
};

/// Polymorphic `cached` JSON field on `TurnEvent`:
/// - `progress` emits a cached token count integer (`128`, `#100`).
/// - `image_stage` emits a boolean cache-hit flag (`true`, `#127` / `neutrino#209`).
pub const CachedValue = union(enum) {
    tokens: u64,
    flag: bool,

    /// Serializes `.tokens` as a JSON integer and `.flag` as a JSON boolean.
    pub fn jsonStringify(self: CachedValue, jw: *std.json.Stringify) std.Io.Writer.Error!void {
        switch (self) {
            .tokens => |n| try jw.write(n),
            .flag => |b| try jw.write(b),
        }
    }

    /// Parses either a JSON boolean (`bool`) or JSON integer (`u64`).
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!CachedValue {
        _ = allocator;
        _ = options;
        return switch (try source.next()) {
            .true => .{ .flag = true },
            .false => .{ .flag = false },
            .number, .allocated_number => |s| .{ .tokens = std.fmt.parseInt(u64, s, 10) catch 0 },
            else => error.UnexpectedToken,
        };
    }

    /// Parses from a `std.json.Value`.
    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) std.json.ParseFromValueError!CachedValue {
        _ = allocator;
        _ = options;
        return switch (source) {
            .bool => |b| .{ .flag = b },
            .integer => |n| .{ .tokens = if (n >= 0) @intCast(n) else 0 },
            else => error.UnexpectedToken,
        };
    }
};

/// One compact `[kind, ms]` entry in the `GET /sessions?timeline=1` strip (`#50`).
pub const TimelinePoint = struct {
    kind: StepKind,
    ms: u64,

    /// Serializes as a compact 2-element JSON tuple `["read", 420]`.
    pub fn jsonStringify(self: TimelinePoint, jw: *std.json.Stringify) std.Io.Writer.Error!void {
        try jw.beginArray();
        try jw.write(@tagName(self.kind));
        try jw.write(self.ms);
        try jw.endArray();
    }

    /// Parses the same tuple back; a kind this program does not know is `.other`.
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!TimelinePoint {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        const kind = try std.json.innerParse(StepValue, allocator, source, options);
        const ms = try std.json.innerParse(u64, allocator, source, options);
        if (try source.next() != .array_end) return error.UnexpectedToken;
        return .{ .kind = if (kind == .kind) kind.kind else .other, .ms = ms };
    }
};

/// One timed action entry exposed on `TaskInfo.actions` (`#50`).
pub const TaskAction = struct {
    ts_ms: i64 = 0,
    kind: StepKind = .other,
    label: []const u8,
    duration_ms: u64 = 0,
};

/// Request body for `POST /tasks/:id/extend` (`#50`).
pub const ExtendTaskRequest = struct {
    steps: u32 = 4,
};

/// Byte offset range `[start, end)` of one highlighted match inside `SearchHit.snippet` (`#51`).
pub const SearchMatchRange = struct {
    start: usize,
    end: usize,
};

/// One search match returned by `GET /search` (`#51`).
pub const SearchHit = struct {
    session_id: []const u8,
    title: ?[]const u8 = null,
    node_id: ?[]const u8 = null,
    kind: []const u8,
    ts: i64 = 0,
    snippet: []const u8,
    match_ranges: []const SearchMatchRange = &.{},
};

/// Response body for `GET /search` (`#51`).
pub const SearchResponse = struct {
    hits: []const SearchHit = &.{},
    next_cursor: ?[]const u8 = null,
};

test "TimelinePoint serializes as compact [kind, ms] JSON tuple (#50)" {
    const gpa = std.testing.allocator;
    const pt: TimelinePoint = .{ .kind = .read, .ms = 420 };
    const encoded = try std.json.Stringify.valueAlloc(gpa, pt, .{});
    defer gpa.free(encoded);
    try std.testing.expectEqualStrings("[\"read\",420]", encoded);
    const back = try std.json.parseFromSlice([]const TimelinePoint, gpa, "[[\"read\",420],[\"sing\",7]]", .{});
    defer back.deinit();
    try std.testing.expectEqual(pt, back.value[0]);
    try std.testing.expectEqual(TimelinePoint{ .kind = .other, .ms = 7 }, back.value[1]);
}
