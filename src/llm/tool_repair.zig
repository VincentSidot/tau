//! Strict schema-aware recovery and sanitization of malformed LLM tool calls (`#129`).
//!
//! Never guesses a command out of junk and never repairs truncated/cut JSON:
//! - Accepts an already-valid known tool name + JSON object as `.ok`.
//! - Recovers known glued-name / `?call_id` / prefix-junk patterns ONLY when
//!   **exactly one** suffix (put after `{`, or `{` directly for empty-object call prefixes)
//!   parses as a valid JSON object containing all required schema fields and ONLY known
//!   schema properties.
//! - Everything else is `.refused`: raw text stays in the stored thread for humans, while
//!   `encodeChatRequestBody` sends `{}` (and `"invalid_tool"` for non-tool names) so broken
//!   JSON is never fed back to the model to copy.

const std = @import("std");
const llm = @import("root.zig");

const Allocator = std.mem.Allocator;

/// Outcome of validating and (when unambiguous & schema-safe) repairing one tool call.
pub const RepairResult = union(enum) {
    /// Already a known tool name with valid JSON object arguments (no repair needed).
    ok,
    /// Unambiguously repaired into a known tool name + schema-valid JSON object (caller frees).
    repaired: struct {
        name: []u8,
        arguments: []u8,

        /// Releases owned repaired strings.
        pub fn deinit(self: *@This(), gpa: Allocator) void {
            gpa.free(self.name);
            gpa.free(self.arguments);
        }
    },
    /// Unreadable tool call (unknown tool name, non-object JSON, cut JSON, or ambiguous junk).
    refused: RefusalKind,
};

/// Reason a tool call was refused by `repairAndValidate`.
pub const RefusalKind = enum {
    unknown_tool,
    invalid_arguments,
};

/// Placeholder tool name written into outbound LLM requests when a stored historical
/// call used a name that is not a valid/available tool (`#129`).
pub const invalid_tool_placeholder: []const u8 = "invalid_tool";

/// Returns `true` iff `raw` parses strictly as a complete JSON object (`{...}`).
pub fn isValidJsonObject(gpa: Allocator, raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return false;
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{}) catch return false;
    defer parsed.deinit();
    return parsed.value == .object;
}

/// Returns `true` iff `s` is a valid simple tool identifier (`[A-Za-z0-9_-]{1,64}`).
pub fn isSimpleToolIdent(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

/// Finds the matching `llm.ToolSchema` in `schemas` by exact name.
pub fn findSchema(schemas: []const llm.ToolSchema, name: []const u8) ?llm.ToolSchema {
    for (schemas) |sc| {
        if (std.mem.eql(u8, sc.name, name)) return sc;
    }
    return null;
}

/// Validates and (when strictly unambiguous against `schemas`) repairs `(raw_name, raw_args)`.
pub fn repairAndValidate(
    gpa: Allocator,
    raw_name: []const u8,
    raw_args: []const u8,
    schemas: []const llm.ToolSchema,
) Allocator.Error!RepairResult {
    const name_trim = std.mem.trim(u8, raw_name, " \t\r\n");
    const args_trim = std.mem.trim(u8, raw_args, " \t\r\n");

    // 1. Fast path: already a known tool with valid JSON object arguments.
    if (findSchema(schemas, name_trim)) |sc| {
        if (args_trim.len == 0) {
            return .{ .repaired = .{
                .name = try gpa.dupe(u8, sc.name),
                .arguments = try gpa.dupe(u8, "{}"),
            } };
        }
        if (isValidJsonObject(gpa, args_trim)) return .ok;

        // Try strict unique-suffix repair against `sc`.
        if (try findUniqueValidSuffix(gpa, args_trim, sc)) |fixed_args| {
            errdefer gpa.free(fixed_args);
            const fixed_name = try gpa.dupe(u8, sc.name);
            return .{ .repaired = .{ .name = fixed_name, .arguments = fixed_args } };
        }
        return .{ .refused = .invalid_arguments };
    }

    // 2. Name recovery: glued JSON (`bash{"cmd":"..."}` / `bash":{"cmd":"..."}`) or `?call_1` suffix.
    var cand_name: ?[]const u8 = null;
    var cand_args: []const u8 = args_trim;
    const args_empty = args_trim.len == 0 or std.mem.eql(u8, args_trim, "{}");
    if (args_empty) {
        if (std.mem.findScalar(u8, name_trim, '{')) |brace| {
            const prefix = std.mem.trimEnd(u8, name_trim[0..brace], " \t:\"?");
            const rest = std.mem.trim(u8, name_trim[brace..], " \t\r\n");
            if (findSchema(schemas, prefix) != null and rest.len >= 2 and rest[rest.len - 1] == '}') {
                cand_name = prefix;
                cand_args = rest;
            }
        }
    }
    if (cand_name == null) {
        if (std.mem.findScalar(u8, name_trim, '?')) |q| {
            const prefix = name_trim[0..q];
            if (findSchema(schemas, prefix) != null) {
                cand_name = prefix;
            }
        }
    }

    const recovered_name = cand_name orelse return .{ .refused = .unknown_tool };
    const sc = findSchema(schemas, recovered_name) orelse return .{ .refused = .unknown_tool };

    if (isValidJsonObject(gpa, cand_args)) {
        // Verify glued JSON matches schema before accepting name-level recovery.
        if (try objectMatchesSchema(gpa, cand_args, sc)) {
            const fixed_name = try gpa.dupe(u8, sc.name);
            errdefer gpa.free(fixed_name);
            const fixed_args = try gpa.dupe(u8, cand_args);
            return .{ .repaired = .{ .name = fixed_name, .arguments = fixed_args } };
        }
        return .{ .refused = .invalid_arguments };
    }

    if (try findUniqueValidSuffix(gpa, cand_args, sc)) |fixed_args| {
        errdefer gpa.free(fixed_args);
        const fixed_name = try gpa.dupe(u8, sc.name);
        return .{ .repaired = .{ .name = fixed_name, .arguments = fixed_args } };
    }
    return .{ .refused = .invalid_arguments };
}

const ParsedSchema = struct {
    parsed: std.json.Parsed(std.json.Value),
    props: ?std.json.ObjectMap,
    required: []const std.json.Value,

    fn init(gpa: Allocator, parameters_json: []const u8) Allocator.Error!?ParsedSchema {
        var p = std.json.parseFromSlice(std.json.Value, gpa, parameters_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (p.value != .object) {
            p.deinit();
            return null;
        }
        const root = p.value.object;
        const props: ?std.json.ObjectMap = if (root.get("properties")) |pv| (if (pv == .object) pv.object else null) else null;
        const req: []const std.json.Value = if (root.get("required")) |rv| (if (rv == .array) rv.array.items else &.{}) else &.{};
        return .{ .parsed = p, .props = props, .required = req };
    }

    fn deinit(self: *ParsedSchema) void {
        self.parsed.deinit();
    }

    fn matchesObject(self: *const ParsedSchema, obj: std.json.ObjectMap, require_non_empty_if_no_required: bool) bool {
        // Must contain EVERY required field.
        for (self.required) |req_val| {
            if (req_val != .string) continue;
            if (!obj.contains(req_val.string)) return false;
        }
        // When repairing from junk on a 0-required-field schema, refuse empty `{}` guesses.
        if (require_non_empty_if_no_required and self.required.len == 0 and obj.count() == 0) {
            return false;
        }
        // Every key in `obj` must be a known property in the schema.
        const props = self.props orelse return false;
        var it = obj.iterator();
        while (it.next()) |kv| {
            if (!props.contains(kv.key_ptr.*)) return false;
        }
        return true;
    }
};

fn objectMatchesSchema(gpa: Allocator, json_obj: []const u8, sc: llm.ToolSchema) Allocator.Error!bool {
    var ps = (try ParsedSchema.init(gpa, sc.parameters_json)) orelse return false;
    defer ps.deinit();
    var p = std.json.parseFromSlice(std.json.Value, gpa, json_obj, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer p.deinit();
    if (p.value != .object) return false;
    return ps.matchesObject(p.value.object, false);
}

/// Accepts ONLY when **exactly one** suffix put after `{` (or `{"` at index 0 for missing
/// opening `{"` like `cmd": "pwd"}`) parses as a valid JSON object having all required
/// schema fields and ONLY known schema properties. Cut/incomplete JSON never ends with `}`
/// and is never repaired (`#129`).
fn findUniqueValidSuffix(gpa: Allocator, raw_args: []const u8, sc: llm.ToolSchema) Allocator.Error!?[]u8 {
    if (raw_args.len < 2 or raw_args[raw_args.len - 1] != '}') return null;

    var ps = (try ParsedSchema.init(gpa, sc.parameters_json)) orelse return null;
    defer ps.deinit();

    var winner: ?[]u8 = null;
    errdefer if (winner) |w| gpa.free(w);
    var match_count: usize = 0;

    // Candidate 0: missing `{"` right at index 0 (e.g. `cmd": "pwd"}`).
    if (raw_args[0] != '{' and raw_args[0] != '"') {
        if (std.mem.find(u8, raw_args, "\":")) |colon| {
            if (colon > 0 and colon <= 64 and isSimpleToolIdent(raw_args[0..colon])) {
                const cand = try gpa.print("{{\"{s}", .{raw_args});
                defer gpa.free(cand);
                if (try isCandidateValid(gpa, cand, &ps, true)) {
                    winner = try gpa.dupe(u8, cand);
                    match_count += 1;
                }
            }
        }
    }

    // Candidate 1..N: every unescaped `"` suffix put after `{` (handles `nowcall_1{"cmd":"..."}`,
    // `cmd\" type=\"string\"", "cmd": "..."}`, `oD2wK9wQpP:path\" type=\"string\"", "path": ...}`, etc.).
    var i: usize = 0;
    while (i < raw_args.len) : (i += 1) {
        if (raw_args[i] != '"') continue;
        if (i > 0 and raw_args[i - 1] == '\\') continue;
        const cand = try gpa.print("{{{s}", .{raw_args[i..]});
        defer gpa.free(cand);
        if (try isCandidateValid(gpa, cand, &ps, true)) {
            if (winner) |w| {
                if (!std.mem.eql(u8, w, cand)) {
                    match_count += 1;
                    if (match_count > 1) {
                        gpa.free(w);
                        winner = null;
                        return null;
                    }
                }
            } else {
                winner = try gpa.dupe(u8, cand);
                match_count = 1;
            }
        }
    }

    // Special case: clean call-id prefix before an empty `{}` on a 0-required-field tool (e.g. `nowcall_1{}`).
    if (match_count == 0 and ps.required.len == 0) {
        if (std.mem.findScalar(u8, raw_args, '{')) |brace| {
            const prefix = std.mem.trimEnd(u8, raw_args[0..brace], " \t:\"?");
            if (brace <= 32 and isSimpleToolIdent(prefix) and std.mem.eql(u8, raw_args[brace..], "{}")) {
                return try gpa.dupe(u8, "{}");
            }
        }
    }

    if (match_count == 1) {
        const w = winner.?;
        if (isValidJsonObject(gpa, w)) return w;
        gpa.free(w);
        return null;
    }
    if (winner) |w| gpa.free(w);
    return null;
}

fn isCandidateValid(gpa: Allocator, cand: []const u8, ps: *const ParsedSchema, require_non_empty: bool) Allocator.Error!bool {
    var p = std.json.parseFromSlice(std.json.Value, gpa, cand, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer p.deinit();
    if (p.value != .object) return false;
    return ps.matchesObject(p.value.object, require_non_empty);
}

test "#129: repairAndValidate repairs unique schema-valid suffixes and refuses junk, ambiguity, and cut commands" {
    const gpa = std.testing.allocator;
    const schemas = [_]llm.ToolSchema{
        .{
            .name = "bash",
            .description = "shell",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"cmd\":{\"type\":\"string\"},\"cwd\":{\"type\":\"string\"},\"timeout_ms\":{\"type\":\"integer\"}},\"required\":[\"cmd\"]}",
        },
        .{
            .name = "read",
            .description = "read",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"offset\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"path\"]}",
        },
        .{
            .name = "eval",
            .description = "eval",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"code\":{\"type\":\"string\"},\"file\":{\"type\":\"string\"}}}",
        },
        .{
            .name = "task_status",
            .description = "status",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"task_id\":{\"type\":\"string\"}}}",
        },
    };

    // 1. Already valid -> .ok
    try std.testing.expectEqual(RepairResult.ok, try repairAndValidate(gpa, "bash", "{\"cmd\":\"ls\"}", &schemas));

    // 2. Classic nowcall_1 prefix & missing {" prefix
    {
        var r = try repairAndValidate(gpa, "bash", "nowcall_1{\"cmd\": \"ls\"}", &schemas);
        defer if (r == .repaired) r.repaired.deinit(gpa);
        try std.testing.expect(r == .repaired);
        try std.testing.expectEqualStrings("{\"cmd\": \"ls\"}", r.repaired.arguments);
    }
    {
        var r = try repairAndValidate(gpa, "bash", "cmd\": \"pwd\"}", &schemas);
        defer if (r == .repaired) r.repaired.deinit(gpa);
        try std.testing.expect(r == .repaired);
        try std.testing.expectEqualStrings("{\"cmd\": \"pwd\"}", r.repaired.arguments);
    }

    // 3. Tekken v15 type="string" junk prefixes from ticket #129 (both escaped and unescaped quotes)
    {
        var r = try repairAndValidate(gpa, "bash", "cmd\\\" type=\\\"string\\\"\", \"cmd\": \"git status\"}", &schemas);
        defer if (r == .repaired) r.repaired.deinit(gpa);
        try std.testing.expect(r == .repaired);
        try std.testing.expectEqualStrings("{\"cmd\": \"git status\"}", r.repaired.arguments);
    }
    {
        var r = try repairAndValidate(gpa, "bash", "cmd\" type=\"string\"\", \"cmd\": \"git status\"}", &schemas);
        defer if (r == .repaired) r.repaired.deinit(gpa);
        try std.testing.expect(r == .repaired);
        try std.testing.expectEqualStrings("{\"cmd\": \"git status\"}", r.repaired.arguments);
    }
    {
        var r = try repairAndValidate(gpa, "read", "oD2wK9wQpP:path\\\" type=\\\"string\\\"\", \"path\": \"src/main.zig\"}", &schemas);
        defer if (r == .repaired) r.repaired.deinit(gpa);
        try std.testing.expect(r == .repaired);
        try std.testing.expectEqualStrings("{\"path\": \"src/main.zig\"}", r.repaired.arguments);
    }
    {
        var r = try repairAndValidate(gpa, "read", "oD2wK9wQpP:path\" type=\"string\"\", \"path\": \"src/main.zig\", \"limit\": 50}", &schemas);
        defer if (r == .repaired) r.repaired.deinit(gpa);
        try std.testing.expect(r == .repaired);
        try std.testing.expectEqualStrings("{\"path\": \"src/main.zig\", \"limit\": 50}", r.repaired.arguments);
    }

    // 4. Glued JSON on tool name & ?call_1 suffix
    {
        var r = try repairAndValidate(gpa, "bash{\"cmd\": \"ls\"}", "{}", &schemas);
        defer if (r == .repaired) r.repaired.deinit(gpa);
        try std.testing.expect(r == .repaired);
        try std.testing.expectEqualStrings("bash", r.repaired.name);
        try std.testing.expectEqualStrings("{\"cmd\": \"ls\"}", r.repaired.arguments);
    }
    {
        var r = try repairAndValidate(gpa, "eval?call_1", "{\"code\":\"(+ 1 2)\"}", &schemas);
        defer if (r == .repaired) r.repaired.deinit(gpa);
        try std.testing.expect(r == .repaired);
        try std.testing.expectEqualStrings("eval", r.repaired.name);
    }

    // 5. Cut command is NEVER repaired!
    try std.testing.expectEqual(
        RepairResult{ .refused = .invalid_arguments },
        try repairAndValidate(gpa, "bash", "{\"cmd\": \"rm -rf /tm", &schemas),
    );

    // 6. Repeated junk `true"}` is refused on BOTH required-field (`bash`) AND 0-required-field (`task_status`) tools!
    try std.testing.expectEqual(
        RepairResult{ .refused = .invalid_arguments },
        try repairAndValidate(gpa, "bash", "true\"}", &schemas),
    );
    try std.testing.expectEqual(
        RepairResult{ .refused = .invalid_arguments },
        try repairAndValidate(gpa, "task_status", "true\"}", &schemas),
    );

    // 7. Ambiguous two valid suffixes -> refused (never guesses!)
    try std.testing.expectEqual(
        RepairResult{ .refused = .invalid_arguments },
        try repairAndValidate(gpa, "bash", "junk, \"cmd\": \"ls\", \"cmd\": \"pwd\"}", &schemas),
    );
    try std.testing.expectEqual(
        RepairResult{ .refused = .invalid_arguments },
        try repairAndValidate(gpa, "bash", "junk, \"timeout_ms\": 5000, \"cmd\": \"ls\"}", &schemas),
    );

    // 8. Unknown field or missing required field -> refused
    try std.testing.expectEqual(
        RepairResult{ .refused = .invalid_arguments },
        try repairAndValidate(gpa, "bash", "junk, \"bogus\": \"ls\"}", &schemas),
    );
    try std.testing.expectEqual(
        RepairResult{ .refused = .invalid_arguments },
        try repairAndValidate(gpa, "bash", "junk, \"timeout_ms\": 5000}", &schemas),
    );

    // 9. Unknown tool name -> refused
    try std.testing.expectEqual(
        RepairResult{ .refused = .unknown_tool },
        try repairAndValidate(gpa, "oD2wK9wQpP:not_a_tool", "{\"cmd\":\"ls\"}", &schemas),
    );

    // 10. Non-object JSON (array, string) -> refused
    try std.testing.expectEqual(
        RepairResult{ .refused = .invalid_arguments },
        try repairAndValidate(gpa, "bash", "[\"ls\"]", &schemas),
    );
}
