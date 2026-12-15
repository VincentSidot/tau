//! Disallows `std.debug.print` in production `src/` files outside `test` blocks.
//! Runtime diagnostics must go through `std.log.scoped(.<module>)` so full-screen
//! TUI rendering is never corrupted by raw stderr writes.

const std = @import("std");
const zlinter = @import("zlinter");

/// Configuration for the `no_debug_print` custom rule.
pub const Config = struct {
    /// Problem severity (`off`, `warning`, or `error`).
    severity: zlinter.rules.LintProblemSeverity = .@"error",
};

/// Builds and returns the `no_debug_print` rule.
pub fn buildRule(options: zlinter.rules.RuleOptions) zlinter.rules.LintRule {
    _ = options;
    return .{
        .rule_id = "no_debug_print",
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
    if (std.mem.find(u8, abs_path, "/src/") == null) return null;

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
        if (!std.mem.eql(u8, tree.tokenSlice(field_tok), "print")) continue;
        if (tree.nodeTag(lhs) != .field_access) continue;
        const lhs_data = tree.nodeData(lhs).node_and_token;
        if (!std.mem.eql(u8, tree.tokenSlice(lhs_data.@"1"), "debug")) continue;
        if (doc.isEnclosedInTestBlock(session, node)) continue;

        try problems.append(session_arena, .{
            .rule_id = rule.rule_id,
            .severity = config.severity,
            .start = .startOfNode(tree, node),
            .end = .endOfNode(tree, node),
            .message = try session_arena.dupe(
                u8,
                "Use `std.log.scoped(.<module>)` instead of `std.debug.print` in `src/`",
            ),
        });
    }

    return if (problems.items.len > 0)
        try zlinter.results.LintResult.init(doc.file_id, problems.items)
    else
        null;
}
