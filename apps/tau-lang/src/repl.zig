//! Interactive raw-mode REPL for `tau-lang` built on `src/tui/` (`RawTerminal`
//! + `input.Parser`) with Up/Down persistent history, Tab autocompletion +
//! inline ghost hints, and live rainbow-paren ANSI syntax highlighting.

const std = @import("std");
const lisp = @import("lisp");
const tui = @import("tui");
const runtime_mod = @import("runtime.zig");
const syntax = @import("syntax.zig");

const Allocator = std.mem.Allocator;
const KeyEvent = tui.input.KeyEvent;

/// Maximum number of history entries retained in memory and persisted on disk.
pub const max_history_entries: usize = 500;

/// Options passed into the interactive REPL.
pub const ReplOptions = struct {
    format: runtime_mod.OutputFormat = .edn,
    show_stats: bool = false,
    budget: lisp.EvalBudget = .{},
    history_path: ?[]const u8 = null,
    no_color: bool = false,
    colorterm: ?[]const u8 = null,
    term_name: ?[]const u8 = null,
};

/// Bounded command history with draft preservation and escaped single-line disk storage.
pub const History = struct {
    gpa: Allocator,
    items: std.ArrayList([]u8) = .empty,
    nav_idx: ?usize = null,
    draft: ?[]u8 = null,

    /// Initializes an empty command history.
    pub fn init(gpa: Allocator) History {
        return .{ .gpa = gpa };
    }

    /// Releases all history strings and saved draft.
    pub fn deinit(self: *History) void {
        for (self.items.items) |s| self.gpa.free(s);
        self.items.deinit(self.gpa);
        if (self.draft) |d| self.gpa.free(d);
    }

    /// Appends a non-empty entry (deduplicating consecutive identical entries).
    pub fn push(self: *History, raw: []const u8) Allocator.Error!void {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return;
        if (self.items.items.len > 0 and std.mem.eql(u8, self.items.items[self.items.items.len - 1], trimmed)) {
            self.resetNav();
            return;
        }
        if (self.items.items.len >= max_history_entries) {
            const oldest = self.items.orderedRemove(0);
            self.gpa.free(oldest);
        }
        const dup = try self.gpa.dupe(u8, trimmed);
        errdefer self.gpa.free(dup);
        try self.items.append(self.gpa, dup);
        self.resetNav();
    }

    /// Moves one step back in history (Up arrow), stashing `current_buf` on first step.
    pub fn prev(self: *History, current_buf: []const u8) Allocator.Error!?[]const u8 {
        if (self.items.items.len == 0) return null;
        if (self.nav_idx) |idx| {
            if (idx == 0) return self.items.items[0];
            self.nav_idx = idx - 1;
            return self.items.items[idx - 1];
        }
        if (self.draft) |d| self.gpa.free(d);
        self.draft = try self.gpa.dupe(u8, current_buf);
        const last = self.items.items.len - 1;
        self.nav_idx = last;
        return self.items.items[last];
    }

    /// Moves one step forward in history (Down arrow), restoring draft at the bottom.
    pub fn next(self: *History) ?[]const u8 {
        const idx = self.nav_idx orelse return null;
        if (idx + 1 < self.items.items.len) {
            self.nav_idx = idx + 1;
            return self.items.items[idx + 1];
        }
        self.nav_idx = null;
        return self.draft orelse "";
    }

    /// Clears active navigation cursor and saved draft.
    pub fn resetNav(self: *History) void {
        self.nav_idx = null;
        if (self.draft) |d| {
            self.gpa.free(d);
            self.draft = null;
        }
    }

    /// Loads escaped history lines from `path` (missing file is ignored cleanly).
    pub fn loadFromFile(self: *History, io: std.Io, path: []const u8) Allocator.Error!void {
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, self.gpa, .limited(2 * 1024 * 1024)) catch return;
        defer self.gpa.free(data);
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const decoded = try unescapeHistoryLine(self.gpa, line);
            defer self.gpa.free(decoded);
            try self.push(decoded);
        }
    }

    /// Persists all history entries atomically to `path` (creating parent dirs as needed).
    pub fn saveToFile(self: *const History, io: std.Io, path: []const u8) void {
        if (std.Io.Dir.path.dirname(path)) |dir| {
            std.Io.Dir.cwd().createDirPath(io, dir) catch return;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        for (self.items.items) |entry| {
            escapeHistoryLine(self.gpa, entry, &out) catch return;
            out.append(self.gpa, '\n') catch return;
        }
        var f = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return;
        defer f.close(io);
        f.writeStreamingAll(io, out.items) catch return;
    }
};

/// Escapes `\` and `\n` so multi-line expressions persist cleanly as one line per entry.
pub fn escapeHistoryLine(gpa: Allocator, src: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    for (src) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => {},
            else => try out.append(gpa, ch),
        }
    }
}

/// Decodes an escaped history line back into its original multi-line text.
pub fn unescapeHistoryLine(gpa: Allocator, line: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == '\\' and i + 1 < line.len) {
            if (line[i + 1] == 'n') {
                try out.append(gpa, '\n');
                i += 2;
                continue;
            }
            if (line[i + 1] == '\\') {
                try out.append(gpa, '\\');
                i += 2;
                continue;
            }
        }
        try out.append(gpa, line[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// High-level action returned by `EditorState.handleKey`.
pub const EditAction = enum {
    none,
    submit,
    cancel_line,
    eof,
    clear_screen,
};

/// Pure, testable multi-line REPL editor state (history + completion + cursor).
pub const EditorState = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    history: History,
    tab_arena: std.heap.ArenaAllocator,
    tab_candidates: [][]const u8 = &.{},
    tab_idx: usize = 0,
    tab_token_start: usize = 0,
    tab_active: bool = false,

    /// Initializes an empty editor state with history.
    pub fn init(gpa: Allocator) EditorState {
        return .{
            .gpa = gpa,
            .history = History.init(gpa),
            .tab_arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    /// Releases buffer, history, and completion scratch arena.
    pub fn deinit(self: *EditorState) void {
        self.buf.deinit(self.gpa);
        self.history.deinit();
        self.tab_arena.deinit();
    }

    /// Clears the active input buffer and completion popup.
    pub fn clearBuf(self: *EditorState) void {
        self.buf.clearRetainingCapacity();
        self.cursor = 0;
        self.clearCompletion();
    }

    /// Replaces the entire buffer with `text` and moves cursor to end.
    pub fn setBuf(self: *EditorState, text: []const u8) Allocator.Error!void {
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(self.gpa, text);
        self.cursor = self.buf.items.len;
        self.clearCompletion();
    }

    /// Inserts arbitrary UTF-8 bytes (e.g. from bracketed paste) at `cursor`.
    pub fn insertSlice(self: *EditorState, bytes: []const u8) Allocator.Error!void {
        self.clearCompletion();
        for (bytes) |b| {
            if (b == '\r') continue;
            try self.buf.insert(self.gpa, self.cursor, b);
            self.cursor += 1;
        }
    }

    /// Handles one decoded `KeyEvent` and returns the resulting `EditAction`.
    pub fn handleKey(
        self: *EditorState,
        ev: KeyEvent,
        user_bindings: []const []const u8,
        blobs: []const lisp.BlobEntry,
        isCompleteFn: *const fn ([]const u8) bool,
    ) Allocator.Error!EditAction {
        if (ev.kind == .release) return .none;
        if (ev.isCtrlC()) {
            self.clearBuf();
            self.history.resetNav();
            return .cancel_line;
        }
        if (ev.mods.ctrl and !ev.mods.alt and ev.code == .char) {
            switch (ev.code.char) {
                'd', 'D' => {
                    if (self.buf.items.len == 0) return .eof;
                    self.deleteForward();
                    return .none;
                },
                'a', 'A' => {
                    self.moveLineStart();
                    return .none;
                },
                'e', 'E' => {
                    self.moveLineEnd();
                    return .none;
                },
                'k', 'K' => {
                    self.clearCompletion();
                    self.buf.shrinkRetainingCapacity(self.cursor);
                    return .none;
                },
                'u', 'U' => {
                    self.clearCompletion();
                    self.deleteRange(0, self.cursor);
                    return .none;
                },
                'w', 'W' => {
                    self.deleteWordBack();
                    return .none;
                },
                'l', 'L' => return .clear_screen,
                'p', 'P' => {
                    try self.historyUp();
                    return .none;
                },
                'n', 'N' => {
                    try self.historyDown();
                    return .none;
                },
                else => return .none,
            }
        }

        switch (ev.code) {
            .enter => {
                self.clearCompletion();
                if (ev.mods.shift or ev.mods.alt) {
                    try self.insertChar('\n');
                    return .none;
                }
                const trimmed = std.mem.trim(u8, self.buf.items, " \t\r\n");
                if (trimmed.len == 0) return .submit;
                if (trimmed[0] == ':' or isCompleteFn(self.buf.items)) return .submit;
                try self.insertChar('\n');
                try self.autoIndent();
                return .none;
            },
            .tab => {
                try self.handleTab(user_bindings, blobs);
                return .none;
            },
            .escape => {
                self.clearCompletion();
                return .none;
            },
            .backspace => {
                self.deleteBackward();
                return .none;
            },
            .delete => {
                self.deleteForward();
                return .none;
            },
            .left => {
                self.clearCompletion();
                if (ev.mods.alt or ev.mods.ctrl) self.moveWordLeft() else self.moveLeft();
                return .none;
            },
            .right => {
                self.clearCompletion();
                if (self.cursor == self.buf.items.len and !ev.mods.alt and !ev.mods.ctrl) {
                    if (try self.acceptGhostHint(user_bindings, blobs)) return .none;
                }
                if (ev.mods.alt or ev.mods.ctrl) self.moveWordRight() else self.moveRight();
                return .none;
            },
            .home => {
                self.moveLineStart();
                return .none;
            },
            .end => {
                self.moveLineEnd();
                return .none;
            },
            .up => {
                try self.historyUp();
                return .none;
            },
            .down => {
                try self.historyDown();
                return .none;
            },
            .char => |cp| {
                if (ev.mods.alt and (cp == 'b' or cp == 'B')) {
                    self.moveWordLeft();
                    return .none;
                }
                if (ev.mods.alt and (cp == 'f' or cp == 'F')) {
                    self.moveWordRight();
                    return .none;
                }
                if (cp < 0x20) return .none;
                try self.insertChar(cp);
                return .none;
            },
            else => return .none,
        }
    }

    /// Computes a dim inline ghost-completion suffix when cursor sits at end of buffer.
    pub fn ghostHint(
        self: *const EditorState,
        aa: Allocator,
        user_bindings: []const []const u8,
        blobs: []const lisp.BlobEntry,
    ) Allocator.Error!?[]const u8 {
        if (self.tab_active or self.cursor != self.buf.items.len or self.buf.items.len == 0) return null;
        const res = try syntax.complete(aa, self.buf.items, self.cursor, user_bindings, blobs);
        if (res.candidates.len == 0) return null;
        const first = res.candidates[0];
        if (first.len <= res.token.prefix.len) return null;
        return first[res.token.prefix.len..];
    }

    fn acceptGhostHint(self: *EditorState, user_bindings: []const []const u8, blobs: []const lisp.BlobEntry) Allocator.Error!bool {
        var tmp = std.heap.ArenaAllocator.init(self.gpa);
        defer tmp.deinit();
        const hint = (try self.ghostHint(tmp.allocator(), user_bindings, blobs)) orelse return false;
        try self.insertSlice(hint);
        return true;
    }

    fn handleTab(self: *EditorState, user_bindings: []const []const u8, blobs: []const lisp.BlobEntry) Allocator.Error!void {
        if (self.tab_active and self.tab_candidates.len > 1) {
            self.tab_idx = (self.tab_idx + 1) % self.tab_candidates.len;
            try self.replaceToken(self.tab_token_start, self.cursor, self.tab_candidates[self.tab_idx]);
            return;
        }
        _ = self.tab_arena.reset(.retain_capacity);
        const aa = self.tab_arena.allocator();
        const res = try syntax.complete(aa, self.buf.items, self.cursor, user_bindings, blobs);
        if (res.candidates.len == 0) {
            self.clearCompletion();
            return;
        }
        if (res.candidates.len == 1) {
            try self.replaceToken(res.token.start, res.token.end, res.candidates[0]);
            self.clearCompletion();
            return;
        }
        self.tab_candidates = res.candidates;
        self.tab_token_start = res.token.start;
        if (res.common_prefix.len > res.token.prefix.len) {
            try self.replaceToken(res.token.start, res.token.end, res.common_prefix);
            self.tab_idx = res.candidates.len - 1;
        } else {
            self.tab_idx = 0;
            try self.replaceToken(res.token.start, res.token.end, res.candidates[0]);
        }
        self.tab_active = true;
    }

    fn replaceToken(self: *EditorState, start: usize, end: usize, replacement: []const u8) Allocator.Error!void {
        self.deleteRange(start, end);
        for (replacement) |b| {
            try self.buf.insert(self.gpa, self.cursor, b);
            self.cursor += 1;
        }
    }

    fn clearCompletion(self: *EditorState) void {
        self.tab_active = false;
        self.tab_candidates = &.{};
        self.tab_idx = 0;
    }

    fn historyUp(self: *EditorState) Allocator.Error!void {
        if (try self.history.prev(self.buf.items)) |entry| {
            try self.setBuf(entry);
        }
    }

    fn historyDown(self: *EditorState) Allocator.Error!void {
        if (self.history.next()) |entry| {
            try self.setBuf(entry);
        }
    }

    fn insertChar(self: *EditorState, cp: u21) Allocator.Error!void {
        self.clearCompletion();
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc) catch return;
        for (enc[0..n]) |b| {
            try self.buf.insert(self.gpa, self.cursor, b);
            self.cursor += 1;
        }
    }

    fn autoIndent(self: *EditorState) Allocator.Error!void {
        var depth: i32 = 0;
        for (self.buf.items[0..self.cursor]) |c| {
            if (c == '(' or c == '[' or c == '{') depth += 1;
            if (c == ')' or c == ']' or c == '}') depth -= 1;
        }
        const spaces: usize = @min(@as(usize, @intCast(@max(depth, 0))) * 2, 16);
        for (0..spaces) |_| {
            try self.buf.insert(self.gpa, self.cursor, ' ');
            self.cursor += 1;
        }
    }

    fn moveLeft(self: *EditorState) void {
        if (self.cursor == 0) return;
        self.cursor -= 1;
        while (self.cursor > 0 and (self.buf.items[self.cursor] & 0xC0) == 0x80) self.cursor -= 1;
    }

    fn moveRight(self: *EditorState) void {
        if (self.cursor >= self.buf.items.len) return;
        self.cursor += 1;
        while (self.cursor < self.buf.items.len and (self.buf.items[self.cursor] & 0xC0) == 0x80) self.cursor += 1;
    }

    fn moveLineStart(self: *EditorState) void {
        self.clearCompletion();
        while (self.cursor > 0 and self.buf.items[self.cursor - 1] != '\n') self.cursor -= 1;
    }

    fn moveLineEnd(self: *EditorState) void {
        self.clearCompletion();
        while (self.cursor < self.buf.items.len and self.buf.items[self.cursor] != '\n') self.cursor += 1;
    }

    fn moveWordLeft(self: *EditorState) void {
        self.clearCompletion();
        while (self.cursor > 0 and isSep(self.buf.items[self.cursor - 1])) self.moveLeft();
        while (self.cursor > 0 and !isSep(self.buf.items[self.cursor - 1])) self.moveLeft();
    }

    fn moveWordRight(self: *EditorState) void {
        self.clearCompletion();
        while (self.cursor < self.buf.items.len and isSep(self.buf.items[self.cursor])) self.moveRight();
        while (self.cursor < self.buf.items.len and !isSep(self.buf.items[self.cursor])) self.moveRight();
    }

    fn deleteBackward(self: *EditorState) void {
        self.clearCompletion();
        if (self.cursor == 0) return;
        const end = self.cursor;
        self.moveLeft();
        self.deleteRange(self.cursor, end);
    }

    fn deleteForward(self: *EditorState) void {
        self.clearCompletion();
        if (self.cursor >= self.buf.items.len) return;
        const start = self.cursor;
        self.moveRight();
        self.deleteRange(start, self.cursor);
    }

    fn deleteWordBack(self: *EditorState) void {
        self.clearCompletion();
        const end = self.cursor;
        self.moveWordLeft();
        self.deleteRange(self.cursor, end);
    }

    fn deleteRange(self: *EditorState, start: usize, end: usize) void {
        if (end <= start or end > self.buf.items.len) return;
        const tail = self.buf.items.len - end;
        std.mem.copyForwards(u8, self.buf.items[start .. start + tail], self.buf.items[end..]);
        self.buf.shrinkRetainingCapacity(self.buf.items.len - (end - start));
        self.cursor = start;
    }
};

fn isSep(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '(' or c == ')' or c == '[' or c == ']' or c == '{' or c == '}';
}

/// Runs the interactive raw-mode `tau-lang` REPL (falls back cleanly if not a TTY).
pub fn runInteractive(
    rt: *runtime_mod.StandaloneRuntime,
    gpa: Allocator,
    io: std.Io,
    blobs: []const lisp.BlobEntry,
    opts: ReplOptions,
    isCompleteFn: *const fn ([]const u8) bool,
    repl_help_text: []const u8,
) void {
    var term = tui.term.RawTerminal.enter(io, .{
        .alt_screen = false,
        .enable_mouse = false,
        .enable_paste = true,
        .enable_focus = false,
        .enable_kitty_keyboard = true,
        .probe_kitty_graphics = false,
        .no_color = opts.no_color,
        .colorterm = opts.colorterm,
        .term_name = opts.term_name,
    }) catch {
        return;
    };
    defer term.deinit(io);
    const use_color = term.caps.color_depth != .none;

    var ed = EditorState.init(gpa);
    defer ed.deinit();
    if (opts.history_path) |hp| {
        ed.history.loadFromFile(io, hp) catch return;
    }
    defer if (opts.history_path) |hp| ed.history.saveToFile(io, hp);

    writeRaw(io, term.stdout_file, "\x1b[?25h");
    if (use_color) {
        writeRaw(io, term.stdout_file, "\x1b[1;38;5;81mtau-lang\x1b[0m \x1b[2mREPL · pure Zig · Up/Down history · Tab complete · :help / :quit\x1b[0m\r\n");
    } else {
        writeRaw(io, term.stdout_file, "tau-lang REPL (pure Zig). Type :help or :quit.\r\n");
    }

    var parser: tui.input.Parser = .{};
    var frame_arena = std.heap.ArenaAllocator.init(gpa);
    defer frame_arena.deinit();
    var prev_cursor_row: usize = 0;
    var show_stats = opts.show_stats;

    while (true) {
        _ = frame_arena.reset(.retain_capacity);
        const fa = frame_arena.allocator();
        const user_bindings = rt.listBindingNames(fa) catch &.{};
        const geom = term.geometry(io);
        prev_cursor_row = renderPrompt(fa, io, term.stdout_file, &ed, user_bindings, blobs, prev_cursor_row, geom.cols, use_color) catch prev_cursor_row;

        var chunk: [256]u8 = undefined;
        const n = term.stdin_file.readStreaming(io, &.{&chunk}) catch break;
        if (n == 0) break;

        var it = parser.feed(chunk[0..n]);
        while (it.next()) |ev| {
            switch (ev) {
                .paste_chunk => |bytes| {
                    ed.insertSlice(bytes) catch break;
                },
                .key => |ke| {
                    const act = ed.handleKey(ke, user_bindings, blobs, isCompleteFn) catch .none;
                    switch (act) {
                        .none => {},
                        .eof => {
                            writeRaw(io, term.stdout_file, "\r\n");
                            return;
                        },
                        .cancel_line => {
                            writeRaw(io, term.stdout_file, "^C\r\n");
                            prev_cursor_row = 0;
                        },
                        .clear_screen => {
                            writeRaw(io, term.stdout_file, "\x1b[2J\x1b[H");
                            prev_cursor_row = 0;
                        },
                        .submit => {
                            // Re-render without completion strip/cursor match, then advance to new line.
                            ed.clearCompletion();
                            prev_cursor_row = renderPrompt(fa, io, term.stdout_file, &ed, user_bindings, blobs, prev_cursor_row, geom.cols, use_color) catch prev_cursor_row;
                            movePastRendered(io, term.stdout_file, ed.buf.items, ed.cursor, geom.cols);
                            prev_cursor_row = 0;

                            const submitted = gpa.dupe(u8, ed.buf.items) catch break;
                            defer gpa.free(submitted);
                            ed.clearBuf();

                            const trimmed = std.mem.trim(u8, submitted, " \t\r\n");
                            if (trimmed.len == 0) continue;
                            if (std.mem.eql(u8, trimmed, ":quit") or std.mem.eql(u8, trimmed, ":q") or std.mem.eql(u8, trimmed, ":exit")) {
                                return;
                            }
                            ed.history.push(trimmed) catch break;
                            if (opts.history_path) |hp| ed.history.saveToFile(io, hp);
                            execReplCommand(rt, gpa, io, term.stdout_file, trimmed, blobs, opts, &show_stats, use_color, repl_help_text);
                        },
                    }
                },
                else => {},
            }
        }
    }
}

fn execReplCommand(
    rt: *runtime_mod.StandaloneRuntime,
    gpa: Allocator,
    io: std.Io,
    stdout_f: std.Io.File,
    trimmed: []const u8,
    blobs: []const lisp.BlobEntry,
    opts: ReplOptions,
    show_stats: *bool,
    use_color: bool,
    repl_help_text: []const u8,
) void {
    if (std.mem.eql(u8, trimmed, ":help")) {
        writeRawCrlf(gpa, io, stdout_f, repl_help_text);
        return;
    }
    if (std.mem.eql(u8, trimmed, ":clear")) {
        writeRaw(io, stdout_f, "\x1b[2J\x1b[H");
        return;
    }
    if (std.mem.eql(u8, trimmed, ":stats")) {
        show_stats.* = !show_stats.*;
        writeRaw(io, stdout_f, if (show_stats.*) "stats: on\r\n" else "stats: off\r\n");
        return;
    }

    var format = opts.format;
    var code_owned: ?[]u8 = null;
    defer if (code_owned) |c| gpa.free(c);
    var code: []const u8 = trimmed;

    if (std.mem.eql(u8, trimmed, ":env")) {
        code = "(env)";
    } else if (std.mem.startsWith(u8, trimmed, ":expand ")) {
        const rest = std.mem.trim(u8, trimmed[":expand ".len..], " \t");
        code_owned = gpa.print("(macroexpand '{s})", .{rest}) catch return;
        code = code_owned.?;
    } else if (std.mem.startsWith(u8, trimmed, ":shape ")) {
        code = std.mem.trim(u8, trimmed[":shape ".len..], " \t");
        format = .shape;
    } else if (std.mem.startsWith(u8, trimmed, ":json ")) {
        code = std.mem.trim(u8, trimmed[":json ".len..], " \t");
        format = .json;
    }

    var res = rt.eval(code, blobs, opts.budget, format) catch {
        writeRaw(io, stdout_f, "\x1b[31merror: out of memory\x1b[0m\r\n");
        return;
    };
    defer res.deinit(gpa);

    if (res.ok) {
        if (use_color and format == .edn) {
            var hi: std.ArrayList(u8) = .empty;
            defer hi.deinit(gpa);
            syntax.highlight(gpa, res.output, null, &hi) catch {
                writeRawCrlf(gpa, io, stdout_f, res.output);
                writeRaw(io, stdout_f, "\r\n");
                return;
            };
            writeRawCrlf(gpa, io, stdout_f, hi.items);
        } else {
            writeRawCrlf(gpa, io, stdout_f, res.output);
        }
        writeRaw(io, stdout_f, "\r\n");
    } else {
        if (use_color) writeRaw(io, stdout_f, "\x1b[1;38;5;203m");
        writeRawCrlf(gpa, io, stdout_f, res.output);
        if (use_color) writeRaw(io, stdout_f, "\x1b[0m");
        writeRaw(io, stdout_f, "\r\n");
    }
    if (show_stats.*) {
        var sb: [160]u8 = undefined;
        const sline = std.mem.print(&sb, "\x1b[2mstats: steps={d} elapsed={d}ms peak_mem={d}B\x1b[0m\r\n", .{
            res.stats.steps,
            res.stats.elapsed_ms,
            res.stats.peak_mem_bytes,
        }) catch "";
        writeRaw(io, stdout_f, sline);
    }
}

const prompt_width: usize = 5; // "tau> " or "...> "

fn renderPrompt(
    aa: Allocator,
    io: std.Io,
    stdout_f: std.Io.File,
    ed: *const EditorState,
    user_bindings: []const []const u8,
    blobs: []const lisp.BlobEntry,
    prev_cursor_row: usize,
    cols_u16: u16,
    use_color: bool,
) Allocator.Error!usize {
    const cols: usize = @max(@as(usize, cols_u16), 20);
    var frame: std.ArrayList(u8) = .empty;
    errdefer frame.deinit(aa);
    try frame.appendSlice(aa, "\x1b[?2026h\x1b[?25l\r");
    if (prev_cursor_row > 0) {
        try frame.print(aa, "\x1b[{d}A", .{prev_cursor_row});
    }
    try frame.appendSlice(aa, "\x1b[J");

    // Highlight entire buffer once so multi-line raw strings and parens stay consistent.
    var hi_buf: std.ArrayList(u8) = .empty;
    errdefer hi_buf.deinit(aa);
    if (use_color) {
        try syntax.highlight(aa, ed.buf.items, ed.cursor, &hi_buf);
    } else {
        try hi_buf.appendSlice(aa, ed.buf.items);
    }

    const prompt_main = if (use_color) "\x1b[1;38;5;81mtau>\x1b[0m " else "tau> ";
    const prompt_cont = if (use_color) "\x1b[2;38;5;81m...>\x1b[0m " else "...> ";

    var line_idx: usize = 0;
    var lit = std.mem.splitScalar(u8, hi_buf.items, '\n');
    while (lit.next()) |hl_line| : (line_idx += 1) {
        if (line_idx > 0) try frame.appendSlice(aa, "\r\n");
        try frame.appendSlice(aa, if (line_idx == 0) prompt_main else prompt_cont);
        try frame.appendSlice(aa, hl_line);
    }

    var extra_rows: usize = 0;
    if (use_color) {
        if (try ed.ghostHint(aa, user_bindings, blobs)) |hint| {
            try frame.appendSlice(aa, "\x1b[2;37m");
            try frame.appendSlice(aa, hint);
            try frame.appendSlice(aa, "\x1b[0m");
        }
    }

    // Candidate strip beneath input when Tab cycling multiple matches.
    if (ed.tab_active and ed.tab_candidates.len > 1) {
        try frame.appendSlice(aa, "\r\n");
        var used: usize = 0;
        const max_show = @min(ed.tab_candidates.len, 10);
        for (ed.tab_candidates[0..max_show], 0..) |cand, i| {
            if (used + cand.len + 3 >= cols) break;
            if (i > 0) {
                try frame.appendSlice(aa, "  ");
                used += 2;
            }
            if (use_color and i == ed.tab_idx) {
                try frame.appendSlice(aa, "\x1b[1;30;48;5;81m ");
                try frame.appendSlice(aa, cand);
                try frame.appendSlice(aa, " \x1b[0m");
                used += cand.len + 2;
            } else {
                if (use_color) try frame.appendSlice(aa, "\x1b[2m");
                try frame.appendSlice(aa, cand);
                if (use_color) try frame.appendSlice(aa, "\x1b[0m");
                used += cand.len;
            }
        }
        if (ed.tab_candidates.len > max_show and used + 8 < cols) {
            try frame.print(aa, " \x1b[2m+{d}\x1b[0m", .{ed.tab_candidates.len - max_show});
        }
        extra_rows = 1;
    }

    // Compute exact visual (row, col) of end-of-buffer vs cursor.
    const end_pos = visualPos(ed.buf.items, ed.buf.items.len, cols);
    const cur_pos = visualPos(ed.buf.items, ed.cursor, cols);
    const total_last_row = end_pos.row + extra_rows;
    if (total_last_row > cur_pos.row) {
        try frame.print(aa, "\x1b[{d}A", .{total_last_row - cur_pos.row});
    }
    try frame.append(aa, '\r');
    if (cur_pos.col > 0) {
        try frame.print(aa, "\x1b[{d}C", .{cur_pos.col});
    }
    try frame.appendSlice(aa, "\x1b[?25h\x1b[?2026l");
    writeRaw(io, stdout_f, frame.items);
    return cur_pos.row;
}

fn movePastRendered(io: std.Io, stdout_f: std.Io.File, buf: []const u8, cursor: usize, cols_u16: u16) void {
    const cols: usize = @max(@as(usize, cols_u16), 20);
    const cur_pos = visualPos(buf, cursor, cols);
    const end_pos = visualPos(buf, buf.len, cols);
    var seq: [32]u8 = undefined;
    if (end_pos.row > cur_pos.row) {
        const s = std.mem.print(&seq, "\x1b[{d}B\r\n", .{end_pos.row - cur_pos.row}) catch "\r\n";
        writeRaw(io, stdout_f, s);
    } else {
        writeRaw(io, stdout_f, "\r\n");
    }
}

const VisualPos = struct { row: usize, col: usize };

fn visualPos(buf: []const u8, byte_pos: usize, cols: usize) VisualPos {
    const limit = @min(byte_pos, buf.len);
    var row: usize = 0;
    var col: usize = prompt_width;
    var i: usize = 0;
    while (i < limit) {
        const ch = buf[i];
        if (ch == '\n') {
            row += 1;
            col = prompt_width;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch 1;
        const step = @min(seq_len, limit - i);
        i += step;
        col += 1;
        if (col >= cols) {
            row += 1;
            col = 0;
        }
    }
    return .{ .row = row, .col = col };
}

fn writeRaw(io: std.Io, f: std.Io.File, bytes: []const u8) void {
    f.writeStreamingAll(io, bytes) catch return;
}

fn writeRawCrlf(gpa: Allocator, io: std.Io, f: std.Io.File, text: []const u8) void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (text) |ch| {
        if (ch == '\n') {
            out.appendSlice(gpa, "\r\n") catch return;
        } else {
            out.append(gpa, ch) catch return;
        }
    }
    f.writeStreamingAll(io, out.items) catch return;
}

test "History navigates up/down preserving draft and round-trips escaped multi-line entries" {
    const gpa = std.testing.allocator;
    var h = History.init(gpa);
    defer h.deinit();

    try h.push("(+ 1 2)");
    try h.push("(+ 1 2)"); // consecutive duplicate ignored
    try h.push("(def a\n  42)");
    try std.testing.expectEqual(@as(usize, 2), h.items.items.len);

    try std.testing.expectEqualStrings("(def a\n  42)", (try h.prev("draft")).?);
    try std.testing.expectEqualStrings("(+ 1 2)", (try h.prev("draft")).?);
    try std.testing.expectEqualStrings("(def a\n  42)", h.next().?);
    try std.testing.expectEqualStrings("draft", h.next().?);

    var enc: std.ArrayList(u8) = .empty;
    defer enc.deinit(gpa);
    try escapeHistoryLine(gpa, "a\\b\nc", &enc);
    try std.testing.expectEqualStrings("a\\\\b\\nc", enc.items);
    const dec = try unescapeHistoryLine(gpa, enc.items);
    defer gpa.free(dec);
    try std.testing.expectEqualStrings("a\\b\nc", dec);
}

test "EditorState supports cursor editing, Up/Down history, Tab cycling, and ghost hints" {
    const gpa = std.testing.allocator;
    var ed = EditorState.init(gpa);
    defer ed.deinit();
    try ed.history.push("(def x 10)");

    const always_complete = struct {
        fn check(_: []const u8) bool {
            return true;
        }
    }.check;

    const user = [_][]const u8{"my-helper"};
    const blobs = [_]lisp.BlobEntry{.{ .name = "patch", .content = "ok" }};

    try ed.setBuf("(defm");
    _ = try ed.handleKey(.{ .code = .tab }, &user, &blobs, always_complete);
    try std.testing.expectEqualStrings("(defmacro", ed.buf.items);
    _ = try ed.handleKey(.{ .code = .tab }, &user, &blobs, always_complete);
    try std.testing.expectEqualStrings("(defmacro", ed.buf.items);
    _ = try ed.handleKey(.{ .code = .tab }, &user, &blobs, always_complete);
    try std.testing.expectEqualStrings("(defmacro!", ed.buf.items);

    try ed.setBuf("(str $pa");
    _ = try ed.handleKey(.{ .code = .right }, &user, &blobs, always_complete);
    try std.testing.expectEqualStrings("(str $patch", ed.buf.items);

    // History Up recalls previous entry, Down restores draft.
    _ = try ed.handleKey(.{ .code = .up }, &user, &blobs, always_complete);
    try std.testing.expectEqualStrings("(def x 10)", ed.buf.items);
    _ = try ed.handleKey(.{ .code = .down }, &user, &blobs, always_complete);
    try std.testing.expectEqualStrings("(str $patch", ed.buf.items);

    // Ctrl-A, Ctrl-K kills whole line.
    _ = try ed.handleKey(.{ .code = .{ .char = 'a' }, .mods = .{ .ctrl = true } }, &user, &blobs, always_complete);
    _ = try ed.handleKey(.{ .code = .{ .char = 'k' }, .mods = .{ .ctrl = true } }, &user, &blobs, always_complete);
    try std.testing.expectEqualStrings("", ed.buf.items);
}
