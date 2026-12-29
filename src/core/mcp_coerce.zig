//! Schema-aware JSON argument coercion for MCP `tools/call` (`#98`).
//!
//! Some models or upstream tool-call parsers double-encode nested `array` or
//! `object` parameters as JSON strings (e.g. `"body_edits": "[{\"old_text\":...}]"`).
//! When a tool's `inputSchema` declares a property as `array` or `object` (and
//! NOT `string`), this pass unwraps valid stringified arrays/objects recursively
//! while leaving all genuine string parameters untouched.

const std = @import("std");

const Allocator = std.mem.Allocator;

const Expectation = struct {
    array: bool = false,
    object: bool = false,
    allows_string: bool = false,
};

/// Coerces stringified `array`/`object` arguments inside `arguments_json` using
/// `schema_json`. Returns `null` when no coercion was needed (zero re-encoding on
/// already-structured calls), or an owned JSON slice when at least one field was
/// unwrapped (`#98`).
pub fn coerceArgumentsAlloc(
    gpa: Allocator,
    arguments_json: []const u8,
    schema_json: []const u8,
) Allocator.Error!?[]u8 {
    const trimmed_args = std.mem.trim(u8, arguments_json, " \t\r\n");
    const trimmed_schema = std.mem.trim(u8, schema_json, " \t\r\n");
    if (trimmed_args.len < 2 or trimmed_args[0] != '{') return null;
    if (trimmed_schema.len < 2 or trimmed_schema[0] != '{') return null;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var args_val = std.json.parseFromSliceLeaky(std.json.Value, a, trimmed_args, .{}) catch return null;
    if (args_val != .object) return null;

    const schema_val = std.json.parseFromSliceLeaky(std.json.Value, a, trimmed_schema, .{}) catch return null;
    if (schema_val != .object) return null;

    if (!coerceValue(a, schema_val, schema_val, &args_val, 0)) return null;

    return try std.json.Stringify.valueAlloc(gpa, args_val, .{});
}

fn resolveRef(root: std.json.Value, schema: std.json.Value, depth: u8) std.json.Value {
    if (depth >= 12 or schema != .object) return schema;
    const ref_v = schema.object.get("$ref") orelse return schema;
    if (ref_v != .string) return schema;
    const ref = ref_v.string;
    if (!std.mem.startsWith(u8, ref, "#/")) return schema;

    var cur = root;
    var it = std.mem.splitScalar(u8, ref[2..], '/');
    while (it.next()) |seg| {
        if (cur != .object) return schema;
        cur = cur.object.get(seg) orelse return schema;
    }
    return resolveRef(root, cur, depth + 1);
}

fn inspectExpectation(root: std.json.Value, raw_schema: std.json.Value, depth: u8) Expectation {
    var exp: Expectation = .{};
    if (depth >= 12) return exp;
    const schema = resolveRef(root, raw_schema, depth);
    if (schema != .object) return exp;
    const obj = schema.object;

    if (obj.get("type")) |tv| {
        switch (tv) {
            .string => |s| applyTypeName(&exp, s),
            .array => |arr| {
                for (arr.items) |it| {
                    if (it == .string) applyTypeName(&exp, it.string);
                }
            },
            else => {},
        }
    }
    if (obj.get("items") != null) exp.array = true;
    if (obj.get("properties") != null) exp.object = true;

    const combinators = [_][]const u8{ "anyOf", "oneOf", "allOf" };
    for (combinators) |comb| {
        if (obj.get(comb)) |cv| {
            if (cv == .array) {
                for (cv.array.items) |sub| {
                    const se = inspectExpectation(root, sub, depth + 1);
                    exp.array = exp.array or se.array;
                    exp.object = exp.object or se.object;
                    exp.allows_string = exp.allows_string or se.allows_string;
                }
            }
        }
    }
    return exp;
}

fn applyTypeName(exp: *Expectation, name: []const u8) void {
    if (std.mem.eql(u8, name, "array")) {
        exp.array = true;
    } else if (std.mem.eql(u8, name, "object")) {
        exp.object = true;
    } else if (std.mem.eql(u8, name, "string")) {
        exp.allows_string = true;
    }
}

fn coerceValue(
    a: Allocator,
    root: std.json.Value,
    raw_schema: std.json.Value,
    val: *std.json.Value,
    depth: u8,
) bool {
    if (depth >= 16) return false;
    const schema = resolveRef(root, raw_schema, depth);
    if (schema != .object) return false;

    var changed = false;

    if (val.* == .string) {
        const exp = inspectExpectation(root, schema, depth);
        if (!exp.allows_string) {
            const trimmed = std.mem.trim(u8, val.string, " \t\r\n");
            if (exp.array and trimmed.len >= 2 and trimmed[0] == '[') {
                if (std.json.parseFromSliceLeaky(std.json.Value, a, trimmed, .{}) catch null) |parsed| {
                    if (parsed == .array) {
                        val.* = parsed;
                        changed = true;
                    }
                }
            } else if (exp.object and trimmed.len >= 2 and trimmed[0] == '{') {
                if (std.json.parseFromSliceLeaky(std.json.Value, a, trimmed, .{}) catch null) |parsed| {
                    if (parsed == .object) {
                        val.* = parsed;
                        changed = true;
                    }
                }
            }
        }
    }

    switch (val.*) {
        .object => |*obj| {
            if (coerceObjectProps(a, root, schema, obj, depth)) changed = true;
        },
        .array => |*arr| {
            if (coerceArrayItems(a, root, schema, arr, depth)) changed = true;
        },
        else => {},
    }
    return changed;
}

fn coerceObjectProps(
    a: Allocator,
    root: std.json.Value,
    schema: std.json.Value,
    obj: *std.json.ObjectMap,
    depth: u8,
) bool {
    if (schema != .object) return false;
    var changed = false;
    const props_opt = if (schema.object.get("properties")) |pv| (if (pv == .object) pv.object else null) else null;
    const addl_opt = if (schema.object.get("additionalProperties")) |av| (if (av == .object) av else null) else null;

    var it = obj.iterator();
    while (it.next()) |entry| {
        const prop_schema: ?std.json.Value = if (props_opt) |ps|
            ps.get(entry.key_ptr.*) orelse addl_opt
        else
            addl_opt;
        if (prop_schema) |ps| {
            if (coerceValue(a, root, ps, entry.value_ptr, depth + 1)) changed = true;
        }
    }

    const combinators = [_][]const u8{ "anyOf", "oneOf", "allOf" };
    for (combinators) |comb| {
        if (schema.object.get(comb)) |cv| {
            if (cv == .array) {
                for (cv.array.items) |sub| {
                    const sub_res = resolveRef(root, sub, depth + 1);
                    if (coerceObjectProps(a, root, sub_res, obj, depth + 1)) changed = true;
                }
            }
        }
    }
    return changed;
}

fn coerceArrayItems(
    a: Allocator,
    root: std.json.Value,
    schema: std.json.Value,
    arr: *std.json.Array,
    depth: u8,
) bool {
    if (schema != .object) return false;
    var changed = false;
    if (schema.object.get("items")) |item_schema| {
        if (item_schema == .object) {
            for (arr.items) |*item| {
                if (coerceValue(a, root, item_schema, item, depth + 1)) changed = true;
            }
        }
    }
    const combinators = [_][]const u8{ "anyOf", "oneOf", "allOf" };
    for (combinators) |comb| {
        if (schema.object.get(comb)) |cv| {
            if (cv == .array) {
                for (cv.array.items) |sub| {
                    const sub_res = resolveRef(root, sub, depth + 1);
                    if (coerceArrayItems(a, root, sub_res, arr, depth + 1)) changed = true;
                }
            }
        }
    }
    return changed;
}

test "mcp_coerce #98: unwraps double-encoded array<object> and nested $defs while leaving string fields untouched" {
    const gpa = std.testing.allocator;

    const schema =
        \\{
        \\  "type": "object",
        \\  "$defs": {
        \\    "BodyEdit": {
        \\      "type": "object",
        \\      "properties": {
        \\        "old_text": { "type": "string" },
        \\        "new_text": { "type": "string" },
        \\        "meta": { "type": "object", "properties": { "tags": { "type": "array", "items": { "type": "string" } } } }
        \\      }
        \\    }
        \\  },
        \\  "properties": {
        \\    "slug": { "type": "string" },
        \\    "body_edits": {
        \\      "type": ["array", "null"],
        \\      "items": { "$ref": "#/$defs/BodyEdit" }
        \\    },
        \\    "raw_note": { "type": "string" },
        \\    "union_str_or_arr": { "anyOf": [ { "type": "string" }, { "type": "array" } ] }
        \\  }
        \\}
    ;

    // 1. Already-structured call returns null (fast path, zero re-serialization).
    const clean_args =
        \\{"slug":"perso-ws","body_edits":[{"old_text":"a","new_text":"b"}],"raw_note":"[1,2,3]","union_str_or_arr":"[1,2]"}
    ;
    try std.testing.expect((try coerceArgumentsAlloc(gpa, clean_args, schema)) == null);

    // 2. Stringified `body_edits` array + nested stringified `meta` object + stringified `tags` array -> unwrapped,
    //    while `raw_note` (string) and `union_str_or_arr` (allows string) remain strings!
    const bad_args =
        \\{"slug":"perso-ws","body_edits":"[{\"old_text\":\"a\",\"new_text\":\"b\",\"meta\":\"{\\\"tags\\\":\\\"[\\\\\\\"x\\\\\\\"]\\\"}\"}]","raw_note":"[{\"keep\":\"as_string\"}]","union_str_or_arr":"[1,2]"}
    ;
    const fixed = (try coerceArgumentsAlloc(gpa, bad_args, schema)).?;
    defer gpa.free(fixed);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, fixed, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("perso-ws", root.get("slug").?.string);
    // `raw_note` and `union_str_or_arr` MUST stay strings.
    try std.testing.expect(root.get("raw_note").? == .string);
    try std.testing.expect(root.get("union_str_or_arr").? == .string);
    // `body_edits` is now a structured JSON array of objects, with nested `meta.tags` unwrapped too.
    const edits = root.get("body_edits").?.array;
    try std.testing.expectEqual(@as(usize, 1), edits.items.len);
    const e0 = edits.items[0].object;
    try std.testing.expectEqualStrings("a", e0.get("old_text").?.string);
    try std.testing.expectEqualStrings("b", e0.get("new_text").?.string);
    const tags = e0.get("meta").?.object.get("tags").?.array;
    try std.testing.expectEqual(@as(usize, 1), tags.items.len);
    try std.testing.expectEqualStrings("x", tags.items[0].string);
}
