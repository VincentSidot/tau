//! Standalone `tau-lang` CLI & interactive REPL — executes `tau-lang` scripts
//! and expressions locally with zero LLM or daemon required, sharing the exact
//! `src/lisp/` and `src/voidfs/` modules used by `tau daemon`.

const std = @import("std");
const protocol = @import("protocol");
const lisp = @import("lisp");
const runtime_mod = @import("runtime.zig");
const syntax = @import("syntax.zig");
const repl = @import("repl.zig");

const Allocator = std.mem.Allocator;

/// Compile-time logging hook routed through `protocol.logging`.
pub const std_options: std.Options = .{
    .log_level = .warn,
    .logFn = protocol.logging.logFn,
};

/// One `--blob name=path` or `--blob-str name=val` CLI argument.
pub const BlobSpec = struct {
    name: []const u8,
    value: []const u8,
    from_file: bool,
};

/// Parsed `tau-lang` command and options.
pub const Command = union(enum) {
    help,
    version,
    exec: ExecOpts,
};

/// Execution options for script, `-e`, stdin, or interactive REPL mode.
pub const ExecOpts = struct {
    expr: ?[]const u8 = null,
    file: ?[]const u8 = null,
    stdin_mode: bool = false,
    format: runtime_mod.OutputFormat = .edn,
    show_stats: bool = false,
    budget: lisp.EvalBudget = .{},
    blobs: []const BlobSpec = &.{},
};

/// Errors returned while parsing `tau-lang` CLI flags.
pub const ParseError = error{
    OutOfMemory,
    UnknownFlag,
    MissingValue,
    InvalidNumber,
    InvalidBlobSpec,
};

/// Parses `argv` (excluding `argv[0]`) into a `Command` (allocates blob specs in `aa`).
pub fn parseArgs(aa: Allocator, args: []const []const u8) ParseError!Command {
    var opts: ExecOpts = .{};
    var blobs: std.ArrayList(BlobSpec) = .empty;
    errdefer blobs.deinit(aa);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "help")) return .help;
        if (std.mem.eql(u8, a, "-V") or std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "version")) return .version;
        if (std.mem.eql(u8, a, "-e") or std.mem.eql(u8, a, "--eval")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.expr = args[i];
        } else if (std.mem.eql(u8, a, "--stdin") or std.mem.eql(u8, a, "-")) {
            opts.stdin_mode = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            opts.format = .json;
        } else if (std.mem.eql(u8, a, "--shape")) {
            opts.format = .shape;
        } else if (std.mem.eql(u8, a, "--stats")) {
            opts.show_stats = true;
        } else if (std.mem.eql(u8, a, "--blob")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            try blobs.append(aa, try splitBlobSpec(args[i], true));
        } else if (std.mem.eql(u8, a, "--blob-str")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            try blobs.append(aa, try splitBlobSpec(args[i], false));
        } else if (std.mem.eql(u8, a, "--max-steps")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.budget.max_steps = std.fmt.parseInt(u64, args[i], 10) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, a, "--timeout-ms")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.budget.timeout_ms = std.fmt.parseInt(u64, args[i], 10) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, a, "--max-mem")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.budget.max_mem_bytes = std.fmt.parseInt(usize, args[i], 10) catch return error.InvalidNumber;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.UnknownFlag;
        } else if (opts.file == null) {
            opts.file = a;
        } else {
            return error.UnknownFlag;
        }
    }
    opts.blobs = try blobs.toOwnedSlice(aa);
    return .{ .exec = opts };
}

fn splitBlobSpec(raw: []const u8, from_file: bool) ParseError!BlobSpec {
    const eq = std.mem.findScalar(u8, raw, '=') orelse return error.InvalidBlobSpec;
    if (eq == 0) return error.InvalidBlobSpec;
    return .{ .name = raw[0..eq], .value = raw[eq + 1 ..], .from_file = from_file };
}

/// Entry point for the standalone `tau-lang` CLI & REPL binary.
pub fn main(init: std.process.Init) u8 {
    if (init.environ_map.get("TAU_LOG")) |spec| protocol.logging.configure(spec);
    const aa = init.arena.allocator();
    const args = init.minimal.args.toSlice(aa) catch return 1;
    const cli_args = if (args.len > 1) args[1..] else &[_][]const u8{};
    const cmd = parseArgs(aa, cli_args) catch |err| {
        writeStderr(init.io, switch (err) {
            error.OutOfMemory => "tau-lang: out of memory\n",
            error.UnknownFlag => "tau-lang: unknown flag (try: tau-lang --help)\n",
            error.MissingValue => "tau-lang: missing flag value (try: tau-lang --help)\n",
            error.InvalidNumber => "tau-lang: invalid numeric flag value\n",
            error.InvalidBlobSpec => "tau-lang: invalid blob spec (expected name=value)\n",
        });
        return 2;
    };

    switch (cmd) {
        .help => {
            writeStdout(init.io, usage_text);
            return 0;
        },
        .version => {
            var buf: [64]u8 = undefined;
            const line = std.mem.print(&buf, "tau-lang {s}\n", .{protocol.version}) catch "tau-lang\n";
            writeStdout(init.io, line);
            return 0;
        },
        .exec => |opts| return runExec(init.gpa, init.io, init.environ_map, opts),
    }
}

fn runExec(gpa: Allocator, io: std.Io, env_map: *const std.process.Environ.Map, opts: ExecOpts) u8 {
    var blob_arena = std.heap.ArenaAllocator.init(gpa);
    defer blob_arena.deinit();
    const ba = blob_arena.allocator();

    const loaded_blobs = loadBlobs(ba, io, opts.blobs) catch |err| {
        var msg_buf: [256]u8 = undefined;
        const msg = std.mem.print(&msg_buf, "tau-lang: failed to load --blob file: {t}\n", .{err}) catch "tau-lang: blob error\n";
        writeStderr(io, msg);
        return 1;
    };

    var rt = runtime_mod.StandaloneRuntime.init(gpa, io, ".") catch {
        writeStderr(io, "tau-lang: failed to initialize runtime\n");
        return 1;
    };
    defer rt.deinit();

    if (opts.expr) |code| {
        return evalAndPrint(&rt, gpa, io, code, loaded_blobs, opts);
    }
    if (opts.file) |path| {
        const src = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8 * 1024 * 1024)) catch |err| {
            var msg_buf: [256]u8 = undefined;
            const msg = std.mem.print(&msg_buf, "tau-lang: cannot read '{s}': {t}\n", .{ path, err }) catch "tau-lang: read failed\n";
            writeStderr(io, msg);
            return 1;
        };
        defer gpa.free(src);
        return evalAndPrint(&rt, gpa, io, src, loaded_blobs, opts);
    }
    const stdin_file = std.Io.File.stdin();
    const is_tty = stdin_file.isTty(io) catch false;
    if (opts.stdin_mode or !is_tty) {
        const src = readAllStdin(gpa, io) catch {
            writeStderr(io, "tau-lang: failed reading stdin\n");
            return 1;
        };
        defer gpa.free(src);
        if (std.mem.trim(u8, src, " \t\r\n").len == 0) return 0;
        return evalAndPrint(&rt, gpa, io, src, loaded_blobs, opts);
    }

    const hist_path: ?[]u8 = if (env_map.get("HOME")) |home|
        gpa.print("{s}/.local/share/tau/tau-lang.history", .{home}) catch null
    else
        null;
    defer if (hist_path) |hp| gpa.free(hp);

    repl.runInteractive(&rt, gpa, io, loaded_blobs, .{
        .format = opts.format,
        .show_stats = opts.show_stats,
        .budget = opts.budget,
        .history_path = hist_path,
        .no_color = env_map.get("NO_COLOR") != null,
        .colorterm = env_map.get("COLORTERM"),
        .term_name = env_map.get("TERM"),
    }, isFormComplete, repl_help_text);
    return 0;
}

fn evalAndPrint(
    rt: *runtime_mod.StandaloneRuntime,
    gpa: Allocator,
    io: std.Io,
    code: []const u8,
    blobs: []const lisp.BlobEntry,
    opts: ExecOpts,
) u8 {
    var res = rt.eval(code, blobs, opts.budget, opts.format) catch {
        writeStderr(io, "tau-lang: out of memory\n");
        return 1;
    };
    defer res.deinit(gpa);

    if (res.ok) {
        writeStdout(io, res.output);
        writeStdout(io, "\n");
    } else {
        writeStderr(io, res.output);
        writeStderr(io, "\n");
    }
    if (opts.show_stats) {
        var sb: [160]u8 = undefined;
        const sline = std.mem.print(&sb, "stats: steps={d} elapsed={d}ms peak_mem={d}B\n", .{
            res.stats.steps,
            res.stats.elapsed_ms,
            res.stats.peak_mem_bytes,
        }) catch "";
        writeStderr(io, sline);
    }
    return if (res.ok) 0 else 1;
}

/// Returns true when parentheses/brackets/braces and string/raw-string delimiters are balanced.
pub fn isFormComplete(src: []const u8) bool {
    var depth: i32 = 0;
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == ';') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        if (ch == '"') {
            i += 1;
            while (i < src.len) {
                if (src[i] == '\\') {
                    i += 2;
                    continue;
                }
                if (src[i] == '"') {
                    i += 1;
                    break;
                }
                i += 1;
            } else return false;
            continue;
        }
        if (ch == '#' and i + 1 < src.len and (src[i + 1] == '[' or src[i + 1] == '=')) {
            var j = i + 1;
            var eqs: usize = 0;
            while (j < src.len and src[j] == '=') {
                eqs += 1;
                j += 1;
            }
            if (j < src.len and src[j] == '[') {
                j += 1;
                var closed = false;
                while (j < src.len) : (j += 1) {
                    if (src[j] == ']' and j + 1 + eqs + 1 <= src.len and src[j + 1 + eqs] == '#') {
                        var ok = true;
                        for (0..eqs) |k| {
                            if (src[j + 1 + k] != '=') {
                                ok = false;
                                break;
                            }
                        }
                        if (ok) {
                            i = j + 1 + eqs + 1;
                            closed = true;
                            break;
                        }
                    }
                }
                if (!closed) return false;
                continue;
            }
        }
        if (ch == '(' or ch == '[' or ch == '{') depth += 1;
        if (ch == ')' or ch == ']' or ch == '}') depth -= 1;
        i += 1;
    }
    return depth <= 0;
}

fn loadBlobs(aa: Allocator, io: std.Io, specs: []const BlobSpec) std.Io.Dir.ReadFileAllocError![]const lisp.BlobEntry {
    const out = try aa.alloc(lisp.BlobEntry, specs.len);
    for (specs, 0..) |sp, i| {
        if (sp.from_file) {
            const data = try std.Io.Dir.cwd().readFileAlloc(io, sp.value, aa, .limited(8 * 1024 * 1024));
            out[i] = .{ .name = sp.name, .content = data };
        } else {
            out[i] = .{ .name = sp.name, .content = sp.value };
        }
    }
    return out;
}

fn readAllStdin(gpa: Allocator, io: std.Io) (Allocator.Error || error{ReadFailed})![]u8 {
    var rbuf: [4096]u8 = undefined;
    var rdr = std.Io.File.stdin().readerStreaming(io, &rbuf);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = rdr.interface.readSliceShort(&chunk) catch return error.ReadFailed;
        if (n == 0) break;
        if (out.items.len + n > 8 * 1024 * 1024) return error.ReadFailed;
        try out.appendSlice(gpa, chunk[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

fn writeStdout(io: std.Io, msg: []const u8) void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buf);
    w.interface.writeAll(msg) catch return;
    w.interface.flush() catch return;
}

fn writeStderr(io: std.Io, msg: []const u8) void {
    var buf: [2048]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(io, &buf);
    w.interface.writeAll(msg) catch return;
    w.interface.flush() catch return;
}

const usage_text =
    \\tau-lang — standalone pure-Zig tau-lang (Clojure-EDN v2) runner & REPL
    \\
    \\Usage:
    \\  tau-lang                           Start interactive REPL (persists def/defn!/defmacro!/*1..*3)
    \\  tau-lang <file.tau>                Execute a tau-lang script file
    \\  tau-lang -e '<expr>'               Evaluate inline expression(s)
    \\  echo '<expr>' | tau-lang           Evaluate from stdin
    \\
    \\Options:
    \\  --blob <name>=<path>               Load file content into named blob ($name)
    \\  --blob-str <name>=<value>          Bind inline string into named blob ($name)
    \\  --json                             Print final result as JSON instead of EDN
    \\  --shape                            Print structural (shape x) summary
    \\  --stats                            Print steps / elapsed_ms / peak_mem to stderr
    \\  --max-steps <N>                    Override step budget (default 50000)
    \\  --timeout-ms <N>                   Override timeout budget in ms (default 15000)
    \\  --max-mem <bytes>                  Override memory budget in bytes (default 8 MiB)
    \\  -h, --help                         Show this help
    \\  -V, --version                      Show version
    \\
;

const repl_help_text =
    \\REPL commands & shortcuts:
    \\  :env              Show persistent bindings (def, defn!, defmacro!, *1..*3)
    \\  :expand <form>    Run (macroexpand '<form>) without evaluating
    \\  :shape <expr>     Evaluate <expr> and print its structural shape
    \\  :json <expr>      Evaluate <expr> and print as JSON
    \\  :stats            Toggle steps/time/memory stats display
    \\  :clear            Clear terminal screen (or Ctrl+L)
    \\  :help             Show this message (or call (help :lisp) for language reference)
    \\  :quit             Exit REPL (or Ctrl+D on empty line)
    \\  Keys: Up/Down history · Tab complete/cycle · Right accept ghost hint · Shift+Enter newline
    \\
;

test "tau-lang parseArgs parses eval, file, blobs, format, and budget flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const c1 = try parseArgs(aa, &.{ "-e", "(+ 1 2)", "--blob-str", "old=abc", "--json", "--stats", "--max-steps", "999" });
    try std.testing.expect(c1 == .exec);
    try std.testing.expectEqualStrings("(+ 1 2)", c1.exec.expr.?);
    try std.testing.expectEqual(runtime_mod.OutputFormat.json, c1.exec.format);
    try std.testing.expect(c1.exec.show_stats);
    try std.testing.expectEqual(@as(u64, 999), c1.exec.budget.max_steps);
    try std.testing.expectEqual(@as(usize, 1), c1.exec.blobs.len);
    try std.testing.expectEqualStrings("old", c1.exec.blobs[0].name);
    try std.testing.expectEqualStrings("abc", c1.exec.blobs[0].value);
    try std.testing.expect(!c1.exec.blobs[0].from_file);

    try std.testing.expectError(error.InvalidBlobSpec, parseArgs(aa, &.{ "--blob-str", "noequals" }));
    try std.testing.expectError(error.UnknownFlag, parseArgs(aa, &.{"--bogus"}));
}

test "tau-lang isFormComplete tracks multi-line forms and raw strings" {
    try std.testing.expect(isFormComplete("(+ 1 2)"));
    try std.testing.expect(!isFormComplete("(defmacro m [x]\n  `(+ ~x 1)"));
    try std.testing.expect(isFormComplete("(defmacro m [x]\n  `(+ ~x 1))"));
    try std.testing.expect(!isFormComplete("(def s #[hello\nworld"));
    try std.testing.expect(isFormComplete("(def s #[hello\nworld]#)"));
    try std.testing.expect(!isFormComplete("(def s #=[has ]# inside"));
    try std.testing.expect(isFormComplete("(def s #=[has ]# inside]=#)"));
}

test {
    _ = runtime_mod;
    _ = syntax;
    _ = repl;
}
