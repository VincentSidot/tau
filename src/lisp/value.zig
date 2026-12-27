//! Immutable Clojure-EDN `Value` representation, `BoundedAllocator`,
//! `(shape x)` structural type summarizer, and JSON <-> EDN codecs (`#21`).

const std = @import("std");
const parser = @import("parser.zig");

const Allocator = std.mem.Allocator;

/// Wraps a backing allocator with a hard byte ceiling (`max_bytes`) so an eval
/// stops cleanly with `error.OutOfMemory` before starving the daemon.
pub const BoundedAllocator = struct {
    backing: Allocator,
    max_bytes: usize,
    used_bytes: usize = 0,
    peak_bytes: usize = 0,
    exceeded: bool = false,

    /// Initializes a bounded allocator wrapper with ceiling `max_bytes`.
    pub fn init(backing: Allocator, max_bytes: usize) BoundedAllocator {
        return .{ .backing = backing, .max_bytes = max_bytes };
    }

    /// Returns a standard `std.mem.Allocator` backed by `self`.
    pub fn allocator(self: *BoundedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *BoundedAllocator = @ptrCast(@alignCast(ctx));
        if (len > self.max_bytes or self.used_bytes + len > self.max_bytes) {
            self.exceeded = true;
            return null;
        }
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.used_bytes += len;
        if (self.used_bytes > self.peak_bytes) self.peak_bytes = self.used_bytes;
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *BoundedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            if (delta > self.max_bytes or self.used_bytes + delta > self.max_bytes) {
                self.exceeded = true;
                return false;
            }
        }
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len >= memory.len) {
            self.used_bytes += new_len - memory.len;
            if (self.used_bytes > self.peak_bytes) self.peak_bytes = self.used_bytes;
        } else {
            self.used_bytes -|= memory.len - new_len;
        }
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *BoundedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            if (delta > self.max_bytes or self.used_bytes + delta > self.max_bytes) {
                self.exceeded = true;
                return null;
            }
        }
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len >= memory.len) {
            self.used_bytes += new_len - memory.len;
            if (self.used_bytes > self.peak_bytes) self.peak_bytes = self.used_bytes;
        } else {
            self.used_bytes -|= memory.len - new_len;
        }
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *BoundedAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        self.used_bytes -|= memory.len;
    }
};

/// Lightweight first-class multimodal image handle referencing a blob in `/void/.../media/`.
pub const ImageRef = struct {
    id: []const u8,
    path: []const u8,
    mime: []const u8,
    width: u32 = 0,
    height: u32 = 0,
    bytes: u64 = 0,
};

/// One named raw text blob passed alongside `code` and referenced as `$name` (`#34`).
pub const BlobEntry = struct {
    name: []const u8,
    content: []const u8,
};

/// One key-value entry in an immutable map.
pub const MapEntry = struct {
    key: []const u8,
    value: Value,
};

/// Immutable lexical binding node for closures.
pub const EnvFrame = struct {
    name: []const u8,
    value: Value,
    parent: ?*const EnvFrame = null,
};

/// Ephemeral closure capturing its lexical `EnvFrame` during a single eval.
pub const Closure = struct {
    name: ?[]const u8 = null,
    params: []const []const u8,
    rest_param: ?[]const u8 = null,
    body: []const parser.Expr,
    env: ?*const EnvFrame = null,
};

/// Pure persistent function definition (`defn!`) with no captured mutable closure state.
pub const PureFn = struct {
    name: []const u8,
    params: []const []const u8,
    rest_param: ?[]const u8 = null,
    body: []const parser.Expr,
};

/// Pure Lisp macro definition (`defmacro` / `defmacro!`, `#34`).
pub const Macro = struct {
    name: []const u8,
    params: []const []const u8,
    rest_param: ?[]const u8 = null,
    body: []const parser.Expr,
    persistent: bool = false,
};

/// Builtin pure-Clojure functions implemented directly in `builtins.zig`.
pub const BuiltinId = enum {
    // Maps & access
    get,
    get_strict,
    get_in,
    get_in_strict,
    assoc,
    assoc_in,
    dissoc,
    merge,
    select_keys,
    keys,
    vals,
    contains_q,
    update,
    // Collections
    map,
    filter,
    remove,
    reduce,
    keep,
    mapcat,
    flatten,
    distinct,
    take,
    drop,
    first,
    rest,
    last,
    nth,
    count,
    empty_q,
    conj,
    concat,
    sort_by,
    group_by,
    frequencies,
    partition,
    zipmap,
    some,
    every_q,
    into,
    range,
    reverse,
    vec,
    hash_map,
    // Strings, regex, JSON
    str,
    subs,
    join,
    split,
    trim,
    lower_case,
    upper_case,
    includes_q,
    starts_with_q,
    ends_with_q,
    replace,
    re_find,
    re_seq,
    re_matches,
    json_parse,
    json_encode,
    // Math & logic
    eq,
    not_eq,
    lt,
    lte,
    gt,
    gte,
    add,
    sub,
    mul,
    div,
    mod,
    min,
    max,
    not_op,
    nil_q,
    some_q,
    to_int,
    to_float,
    // Introspection & validation
    type_of,
    shape,
    bytes,
    assert_shape,
    // Metaprogramming & type predicates (#34)
    list,
    cons,
    apply,
    symbol_fn,
    keyword_fn,
    gensym,
    list_q,
    vec_q,
    map_q,
    symbol_q,
    keyword_q,
    string_q,
    number_q,
    fn_q,
};

/// Immutable data value manipulated by the Clojure-EDN evaluator.
pub const Value = union(enum) {
    nil,
    bool: bool,
    int: i64,
    float: f64,
    string: []const u8,
    keyword: []const u8,
    symbol: []const u8,
    list: []const Value,
    vec: []const Value,
    map: []const MapEntry,
    image: ImageRef,
    builtin: BuiltinId,
    closure: *const Closure,
    pure_fn: *const PureFn,
    macro: *const Macro,

    /// Clojure truthiness: only `nil` and `false` are falsy.
    pub fn isTruthy(self: Value) bool {
        return switch (self) {
            .nil => false,
            .bool => |b| b,
            else => true,
        };
    }

    /// Returns a concise type name suitable for `(type x)` and diagnostics.
    pub fn typeName(self: Value) []const u8 {
        return switch (self) {
            .nil => "nil",
            .bool => "bool",
            .int => "int",
            .float => "float",
            .string => "string",
            .keyword => "keyword",
            .symbol => "symbol",
            .list => "list",
            .vec => "vec",
            .map => "map",
            .image => "image",
            .builtin, .closure, .pure_fn => "fn",
            .macro => "macro",
        };
    }

    /// Extracts a map-key string from a keyword or string value, or `null`.
    pub fn asKey(self: Value) ?[]const u8 {
        return switch (self) {
            .keyword => |k| k,
            .string => |s| s,
            else => null,
        };
    }

    /// Deep structural equality (no implicit string/number coercion).
    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) {
            if (a == .int and b == .float) return @as(f64, @floatFromInt(a.int)) == b.float;
            if (a == .float and b == .int) return a.float == @as(f64, @floatFromInt(b.int));
            return false;
        }
        return switch (a) {
            .nil => true,
            .bool => |v| v == b.bool,
            .int => |v| v == b.int,
            .float => |v| v == b.float,
            .string => |v| std.mem.eql(u8, v, b.string),
            .keyword => |v| std.mem.eql(u8, v, b.keyword),
            .symbol => |v| std.mem.eql(u8, v, b.symbol),
            .list => |la| {
                const lb = b.list;
                if (la.len != lb.len) return false;
                for (la, lb) |x, y| if (!x.eql(y)) return false;
                return true;
            },
            .vec => |va| {
                const vb = b.vec;
                if (va.len != vb.len) return false;
                for (va, vb) |x, y| if (!x.eql(y)) return false;
                return true;
            },
            .map => |ma| {
                const mb = b.map;
                if (ma.len != mb.len) return false;
                for (ma) |ea| {
                    const vb = mapGet(mb, ea.key) orelse return false;
                    if (!ea.value.eql(vb)) return false;
                }
                return true;
            },
            .image => |ia| std.mem.eql(u8, ia.id, b.image.id) and std.mem.eql(u8, ia.path, b.image.path),
            .builtin => |ba| ba == b.builtin,
            .closure => |ca| ca == b.closure,
            .pure_fn => |pa| pa == b.pure_fn,
            .macro => |ma| ma == b.macro,
        };
    }

    /// Estimates owned memory footprint in bytes (for `ValueStore` quotas and `(bytes x)`).
    pub fn approxBytes(self: Value) usize {
        return switch (self) {
            .nil, .bool, .int, .float, .builtin => 16,
            .string => |s| 24 + s.len,
            .keyword => |k| 24 + k.len,
            .symbol => |s| 24 + s.len,
            .image => |im| 64 + im.id.len + im.path.len + im.mime.len,
            .list => |ls| blk: {
                var sum: usize = 24;
                for (ls) |item| sum += item.approxBytes();
                break :blk sum;
            },
            .vec => |vs| blk: {
                var sum: usize = 24;
                for (vs) |item| sum += item.approxBytes();
                break :blk sum;
            },
            .map => |ms| blk: {
                var sum: usize = 24;
                for (ms) |entry| sum += 24 + entry.key.len + entry.value.approxBytes();
                break :blk sum;
            },
            .closure => 64,
            .pure_fn => |pf| 64 + pf.name.len + pf.params.len * 16 + pf.body.len * 32,
            .macro => |mc| 64 + mc.name.len + mc.params.len * 16 + mc.body.len * 32,
        };
    }
};

/// Looks up `key` in `entries`.
pub fn mapGet(entries: []const MapEntry, key: []const u8) ?Value {
    for (entries) |e| {
        if (std.mem.eql(u8, e.key, key)) return e.value;
    }
    return null;
}

/// Returns a new map slice with `key -> val` inserted or replaced.
pub fn mapAssoc(aa: Allocator, entries: []const MapEntry, key: []const u8, val: Value) Allocator.Error![]const MapEntry {
    for (entries, 0..) |e, idx| {
        if (std.mem.eql(u8, e.key, key)) {
            const out = try aa.dupe(MapEntry, entries);
            out[idx].value = val;
            return out;
        }
    }
    const out = try aa.alloc(MapEntry, entries.len + 1);
    @memcpy(out[0..entries.len], entries);
    out[entries.len] = .{ .key = try aa.dupe(u8, key), .value = val };
    return out;
}

/// Returns a new map slice with `key` removed (if present).
pub fn mapDissoc(aa: Allocator, entries: []const MapEntry, key: []const u8) Allocator.Error![]const MapEntry {
    var found: ?usize = null;
    for (entries, 0..) |e, idx| {
        if (std.mem.eql(u8, e.key, key)) {
            found = idx;
            break;
        }
    }
    const rm_idx = found orelse return entries;
    const out = try aa.alloc(MapEntry, entries.len - 1);
    @memcpy(out[0..rm_idx], entries[0..rm_idx]);
    @memcpy(out[rm_idx..], entries[rm_idx + 1 ..]);
    return out;
}

/// Deep-clones a pure value into `dst_aa` (rejects ephemeral closures with `error.NotPersistable`).
pub fn deepClone(dst_aa: Allocator, v: Value) (Allocator.Error || error{NotPersistable})!Value {
    return switch (v) {
        .nil => .nil,
        .bool => |b| .{ .bool = b },
        .int => |n| .{ .int = n },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = try dst_aa.dupe(u8, s) },
        .keyword => |k| .{ .keyword = try dst_aa.dupe(u8, k) },
        .symbol => |s| .{ .symbol = try dst_aa.dupe(u8, s) },
        .builtin => |b| .{ .builtin = b },
        .image => |im| .{ .image = .{
            .id = try dst_aa.dupe(u8, im.id),
            .path = try dst_aa.dupe(u8, im.path),
            .mime = try dst_aa.dupe(u8, im.mime),
            .width = im.width,
            .height = im.height,
            .bytes = im.bytes,
        } },
        .list => |ls| blk: {
            const out = try dst_aa.alloc(Value, ls.len);
            for (ls, 0..) |item, i| out[i] = try deepClone(dst_aa, item);
            break :blk .{ .list = out };
        },
        .vec => |vs| blk: {
            const out = try dst_aa.alloc(Value, vs.len);
            for (vs, 0..) |item, i| out[i] = try deepClone(dst_aa, item);
            break :blk .{ .vec = out };
        },
        .map => |ms| blk: {
            const out = try dst_aa.alloc(MapEntry, ms.len);
            for (ms, 0..) |e, i| {
                out[i] = .{
                    .key = try dst_aa.dupe(u8, e.key),
                    .value = try deepClone(dst_aa, e.value),
                };
            }
            break :blk .{ .map = out };
        },
        .pure_fn => |pf| blk: {
            const cloned = try dst_aa.create(PureFn);
            const params = try dst_aa.alloc([]const u8, pf.params.len);
            for (pf.params, 0..) |p, i| params[i] = try dst_aa.dupe(u8, p);
            cloned.* = .{
                .name = try dst_aa.dupe(u8, pf.name),
                .params = params,
                .rest_param = if (pf.rest_param) |rp| try dst_aa.dupe(u8, rp) else null,
                .body = try parser.cloneExprs(dst_aa, pf.body),
            };
            break :blk .{ .pure_fn = cloned };
        },
        .macro => |mc| blk: {
            const cloned = try dst_aa.create(Macro);
            const params = try dst_aa.alloc([]const u8, mc.params.len);
            for (mc.params, 0..) |p, i| params[i] = try dst_aa.dupe(u8, p);
            cloned.* = .{
                .name = try dst_aa.dupe(u8, mc.name),
                .params = params,
                .rest_param = if (mc.rest_param) |rp| try dst_aa.dupe(u8, rp) else null,
                .body = try parser.cloneExprs(dst_aa, mc.body),
                .persistent = mc.persistent,
            };
            break :blk .{ .macro = cloned };
        },
        .closure => return error.NotPersistable,
    };
}

/// Formats a compact structural schema summary for `(shape x)`.
pub fn formatShape(aa: Allocator, v: Value, out: *std.ArrayList(u8), depth: usize) Allocator.Error!void {
    if (depth >= 4) {
        try out.appendSlice(aa, "...");
        return;
    }
    switch (v) {
        .nil => try out.appendSlice(aa, "nil"),
        .bool => try out.appendSlice(aa, "bool"),
        .int => try out.appendSlice(aa, "int"),
        .float => try out.appendSlice(aa, "float"),
        .string => try out.appendSlice(aa, "str"),
        .keyword => try out.appendSlice(aa, "kw"),
        .symbol => try out.appendSlice(aa, "sym"),
        .builtin, .closure, .pure_fn => try out.appendSlice(aa, "fn"),
        .macro => try out.appendSlice(aa, "macro"),
        .image => |im| try out.print(aa, "image({d}x{d}, {s})", .{ im.width, im.height, im.mime }),
        .list => |ls| {
            try out.print(aa, "list[{d}]", .{ls.len});
            if (ls.len == 0) return;
            try out.appendSlice(aa, " of ");
            try formatShape(aa, ls[0], out, depth + 1);
        },
        .vec => |vs| {
            try out.print(aa, "vec[{d}]", .{vs.len});
            if (vs.len == 0) return;
            try out.appendSlice(aa, " of ");
            // Sample up to 8 elements to detect homogenous vs mixed types.
            const sample_n = @min(vs.len, 8);
            var all_maps = true;
            for (vs[0..sample_n]) |item| {
                if (item != .map) {
                    all_maps = false;
                    break;
                }
            }
            if (all_maps) {
                try formatMergedMapShape(aa, vs[0..sample_n], out, depth + 1);
            } else {
                var same_tag = true;
                const first_tag = std.meta.activeTag(vs[0]);
                for (vs[1..sample_n]) |item| {
                    if (std.meta.activeTag(item) != first_tag) {
                        same_tag = false;
                        break;
                    }
                }
                if (same_tag) {
                    try formatShape(aa, vs[0], out, depth + 1);
                } else {
                    try out.appendSlice(aa, "any");
                }
            }
        },
        .map => |ms| {
            try out.append(aa, '{');
            const limit = @min(ms.len, 12);
            for (ms[0..limit], 0..) |e, i| {
                if (i > 0) try out.appendSlice(aa, ", ");
                try out.print(aa, "{s}: ", .{e.key});
                try formatShape(aa, e.value, out, depth + 1);
            }
            if (ms.len > limit) try out.print(aa, ", +{d} more", .{ms.len - limit});
            try out.append(aa, '}');
        },
    }
}

fn formatMergedMapShape(aa: Allocator, maps: []const Value, out: *std.ArrayList(u8), depth: usize) Allocator.Error!void {
    const KeyInfo = struct { key: []const u8, sample: Value, count: usize, has_nil: bool };
    var infos: std.ArrayList(KeyInfo) = .empty;
    errdefer infos.deinit(aa);
    for (maps) |mv| {
        for (mv.map) |e| {
            var idx_opt: ?usize = null;
            for (infos.items, 0..) |ki, i| {
                if (std.mem.eql(u8, ki.key, e.key)) {
                    idx_opt = i;
                    break;
                }
            }
            if (idx_opt) |idx| {
                infos.items[idx].count += 1;
                if (e.value == .nil) infos.items[idx].has_nil = true else if (infos.items[idx].sample == .nil) infos.items[idx].sample = e.value;
            } else if (infos.items.len < 12) {
                try infos.append(aa, .{
                    .key = e.key,
                    .sample = e.value,
                    .count = 1,
                    .has_nil = e.value == .nil,
                });
            }
        }
    }
    try out.append(aa, '{');
    for (infos.items, 0..) |ki, i| {
        if (i > 0) try out.appendSlice(aa, ", ");
        try out.print(aa, "{s}: ", .{ki.key});
        try formatShape(aa, ki.sample, out, depth);
        if (ki.count < maps.len or ki.has_nil) try out.append(aa, '?');
    }
    try out.append(aa, '}');
}

/// Formats `v` into compact EDN syntax (bounded by `max_bytes` soft cap).
pub fn formatEdn(aa: Allocator, v: Value, out: *std.ArrayList(u8), max_bytes: usize) Allocator.Error!void {
    if (out.items.len >= max_bytes) return;
    switch (v) {
        .nil => try out.appendSlice(aa, "nil"),
        .bool => |b| try out.appendSlice(aa, if (b) "true" else "false"),
        .int => |n| try out.print(aa, "{d}", .{n}),
        .float => |f| try out.print(aa, "{d}", .{f}),
        .keyword => |k| try out.print(aa, ":{s}", .{k}),
        .symbol => |s| try out.appendSlice(aa, s),
        .string => |s| try appendEscapedString(aa, out, s),
        .image => |im| try out.print(aa, "#img{{:id \"{s}\" :path \"{s}\" :w {d} :h {d}}}", .{ im.id, im.path, im.width, im.height }),
        .builtin => |b| try out.print(aa, "#fn<{s}>", .{@tagName(b)}),
        .closure => |c| try out.print(aa, "#fn<{s}>", .{c.name orelse "anon"}),
        .pure_fn => |pf| try out.print(aa, "#defn!<{s}>", .{pf.name}),
        .macro => |mc| try out.print(aa, "#{s}<{s}>", .{ if (mc.persistent) "defmacro!" else "defmacro", mc.name }),
        .list => |ls| {
            try out.append(aa, '(');
            for (ls, 0..) |item, i| {
                if (out.items.len >= max_bytes) {
                    try out.appendSlice(aa, " ...");
                    break;
                }
                if (i > 0) try out.append(aa, ' ');
                try formatEdn(aa, item, out, max_bytes);
            }
            try out.append(aa, ')');
        },
        .vec => |vs| {
            try out.append(aa, '[');
            for (vs, 0..) |item, i| {
                if (out.items.len >= max_bytes) {
                    try out.appendSlice(aa, " ...");
                    break;
                }
                if (i > 0) try out.append(aa, ' ');
                try formatEdn(aa, item, out, max_bytes);
            }
            try out.append(aa, ']');
        },
        .map => |ms| {
            try out.append(aa, '{');
            for (ms, 0..) |e, i| {
                if (out.items.len >= max_bytes) {
                    try out.appendSlice(aa, " ...");
                    break;
                }
                if (i > 0) try out.append(aa, ' ');
                try out.print(aa, ":{s} ", .{e.key});
                try formatEdn(aa, e.value, out, max_bytes);
            }
            try out.append(aa, '}');
        },
    }
}

/// Serializes `v` to strict JSON into `out`.
pub fn toJson(aa: Allocator, v: Value, out: *std.ArrayList(u8)) Allocator.Error!void {
    switch (v) {
        .nil => try out.appendSlice(aa, "null"),
        .bool => |b| try out.appendSlice(aa, if (b) "true" else "false"),
        .int => |n| try out.print(aa, "{d}", .{n}),
        .float => |f| if (std.math.isNan(f) or std.math.isInf(f)) try out.appendSlice(aa, "null") else try out.print(aa, "{d}", .{f}),
        .string => |s| try appendEscapedString(aa, out, s),
        .keyword => |k| try appendEscapedString(aa, out, k),
        .symbol => |s| try appendEscapedString(aa, out, s),
        .image => |im| try out.print(aa, "{{\"id\":\"{s}\",\"path\":\"{s}\",\"mime\":\"{s}\",\"width\":{d},\"height\":{d},\"bytes\":{d}}}", .{ im.id, im.path, im.mime, im.width, im.height, im.bytes }),
        .builtin, .closure, .pure_fn, .macro => try out.appendSlice(aa, "null"),
        .list => |ls| {
            try out.append(aa, '[');
            for (ls, 0..) |item, i| {
                if (i > 0) try out.append(aa, ',');
                try toJson(aa, item, out);
            }
            try out.append(aa, ']');
        },
        .vec => |vs| {
            try out.append(aa, '[');
            for (vs, 0..) |item, i| {
                if (i > 0) try out.append(aa, ',');
                try toJson(aa, item, out);
            }
            try out.append(aa, ']');
        },
        .map => |ms| {
            try out.append(aa, '{');
            for (ms, 0..) |e, i| {
                if (i > 0) try out.append(aa, ',');
                try appendEscapedString(aa, out, e.key);
                try out.append(aa, ':');
                try toJson(aa, e.value, out);
            }
            try out.append(aa, '}');
        },
    }
}

/// Parses JSON bytes into an immutable `Value` allocated in `aa`.
pub fn fromJson(aa: Allocator, json_bytes: []const u8) (Allocator.Error || error{InvalidJson})!Value {
    const parsed = std.json.parseFromSlice(std.json.Value, aa, json_bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    return try fromStdJson(aa, parsed.value);
}

fn fromStdJson(aa: Allocator, jv: std.json.Value) Allocator.Error!Value {
    return switch (jv) {
        .null => .nil,
        .bool => |b| .{ .bool = b },
        .integer => |n| .{ .int = n },
        .float => |f| .{ .float = f },
        .number_string => |s| if (std.fmt.parseFloat(f64, s)) |f| .{ .float = f } else |_| .{ .string = try aa.dupe(u8, s) },
        .string => |s| .{ .string = try aa.dupe(u8, s) },
        .array => |arr| blk: {
            const out = try aa.alloc(Value, arr.items.len);
            for (arr.items, 0..) |item, i| out[i] = try fromStdJson(aa, item);
            break :blk .{ .vec = out };
        },
        .object => |obj| blk: {
            const out = try aa.alloc(MapEntry, obj.count());
            var it = obj.iterator();
            var idx: usize = 0;
            while (it.next()) |kv| : (idx += 1) {
                out[idx] = .{
                    .key = try aa.dupe(u8, kv.key_ptr.*),
                    .value = try fromStdJson(aa, kv.value_ptr.*),
                };
            }
            break :blk .{ .map = out };
        },
    };
}

fn appendEscapedString(aa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(aa, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(aa, "\\\""),
            '\\' => try out.appendSlice(aa, "\\\\"),
            '\n' => try out.appendSlice(aa, "\\n"),
            '\r' => try out.appendSlice(aa, "\\r"),
            '\t' => try out.appendSlice(aa, "\\t"),
            else => if (ch < 0x20) try out.print(aa, "\\u{x:0>4}", .{ch}) else try out.append(aa, ch),
        }
    }
    try out.append(aa, '"');
}

test "BoundedAllocator enforces ceiling cleanly without leaking" {
    var ba = BoundedAllocator.init(std.testing.allocator, 128);
    const a = ba.allocator();
    const p1 = try a.alloc(u8, 64);
    defer a.free(p1);
    try std.testing.expectEqual(@as(usize, 64), ba.used_bytes);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 128));
    try std.testing.expect(ba.exceeded);
}

test "formatShape summarizes vectors of maps with optional keys and ImageRef" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const v = try fromJson(aa, "[{\"id\":1,\"title\":\"a\"},{\"id\":2,\"title\":\"b\",\"assignee\":\"alice\"}]");
    var buf: std.ArrayList(u8) = .empty;
    try formatShape(aa, v, &buf, 0);
    try std.testing.expectEqualStrings("vec[2] of {id: int, title: str, assignee: str?}", buf.items);

    var img_buf: std.ArrayList(u8) = .empty;
    const im: Value = .{ .image = .{ .id = "i1", .path = "/void/self/media/i1.png", .mime = "image/png", .width = 512, .height = 512, .bytes = 1024 } };
    try formatShape(aa, im, &img_buf, 0);
    try std.testing.expectEqualStrings("image(512x512, image/png)", img_buf.items);
}
