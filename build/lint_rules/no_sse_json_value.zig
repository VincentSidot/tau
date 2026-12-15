//! Disallows dynamic `std.json.Value` parsing inside `src/llm/sse.zig` outside
//! `test` blocks so the per-token SSE hot loop stays typed and allocation-free.

const std = @import("std");
const zlinter = @import("zlinter");

/// Configuration for the `no_sse_json_value` custom rule.
pub const Config = struct {
    /// Problem severity (`off`, `warning`, or `error`).
    severity: zlinter.rules.LintProblemSeverity = .@"error",
};

/// Builds and returns the `no_sse_json_value` rule.
pub fn buildRule(options: zlinter.rules.RuleOptions) zlinter.rules.LintRule {
    _ = options;
    return .{
        .rule_id = "no_sse_json_value",
        .run = &run,
    };
}

fn run(
    rule: zlinter.rules.LintRule,
    session: *zlinter.session.LintSession,
    doc: *const zlinter.session.LintDocument,
    options: zlinter.rules.RunOptions,
) zlinter.rules.RunError!?zlinter.results.LintResult {
    const config = options.getConfig(Config);
    if (config.severity == .off) return null;

    const abs_path = doc.fileAbsPath(session);
    if (!std.mem.endsWith(u8, abs_path, "/src/llm/sse.zig")) return null;

    const session_arena = session.runtime.sessionArena();
    const rule_arena = session.runtime.ruleArena();
    var problems: std.ArrayList(zlinter.results.LintProblem) = .empty;
    errdefer problems.deinit(session_arena);

    const tree = doc.tree(session);
    var it = try doc.nodeLineageIterator(.root, rule_arena);
    while (try it.next()) |tuple| {
        const node = tuple[0];
        if (tree.nodeTag(node) != .field_access) continue;
        const data = tree.nodeData(node).node_and_token;
        const lhs = data.@"0";
        const field_tok = data.@"1";
        if (!std.mem.eql(u8, tree.tokenSlice(field_tok), "Value")) continue;
        const lhs_last = tree.lastToken(lhs);
        if (!std.mem.eql(u8, tree.tokenSlice(lhs_last), "json")) continue;
        if (doc.isEnclosedInTestBlock(session, node)) continue;

        try problems.append(session_arena, .{
            .rule_id = rule.rule_id,
            .severity = config.severity,
            .start = .startOfNode(tree, node),
            .end = .endOfNode(tree, node),
            .message = try session_arena.dupe(
                u8,
                "Avoid dynamic `json.Value` in `src/llm/sse.zig`; decode into typed structs on reusable buffers",
            ),
        });
    }

    return if (problems.items.len > 0)
        try zlinter.results.LintResult.init(doc.file_id, problems.items)
    else
        null;
}
