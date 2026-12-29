//! The person's own editor for a text of `tau chat`: the terminal is lent to it, and taken back
//! when it ends. The text goes through a file in memory, that only they can read, and that is
//! deleted whatever happens.

const std = @import("std");
const builtin = @import("builtin");
const tui = @import("tui");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Event = chat_stream.ChatAsyncEvent;
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(Event);
const log = std.log.scoped(.chat);

const max_text = 4 << 20;
const max_args = 16;
const folder = "tau-edit-";

/// What the environment says of editors and folders, read once at the start.
pub const Env = struct {
    visual: []const u8 = "",
    editor: []const u8 = "",
    path: []const u8 = "",
    /// Where a file is only in memory, else the usual place for those that do not last.
    run: []const u8 = "",
    tmp: []const u8 = "/tmp",

    /// Reads it. The slices borrow from `map`.
    pub fn fromMap(map: *const std.process.Environ.Map) Env {
        const tmp = map.get("TMPDIR") orelse "";
        return .{
            .visual = map.get("VISUAL") orelse "",
            .editor = map.get("EDITOR") orelse "",
            .path = map.get("PATH") orelse "",
            .run = map.get("XDG_RUNTIME_DIR") orelse "",
            .tmp = if (tmp.len > 0) tmp else "/tmp",
        };
    }
};

/// Which text it is.
pub const What = enum { line, knowledge };

/// The text as it is now.
pub const Back = struct {
    what: What,
    /// Empty unless `how` is `written`.
    text: []u8 = &.{},
    how: How,

    /// How it ended.
    pub const How = enum {
        /// The file was written, even with the same words.
        written,
        untouched,
        /// The editor ended with an error: the person gave up.
        refused,
        nobody,
        /// There is no place for the file, or it cannot be read.
        broken,

        /// What to say of it, when nothing comes of it.
        pub fn words(self: How) []const u8 {
            return switch (self) {
                .written => "",
                .untouched => "Nothing changed, nothing was sent",
                .refused => "The editor gave up, nothing was sent",
                .nobody => "No editor here: set EDITOR, or install vim or nano",
                .broken => "The file for the editor cannot be made or read",
            };
        }
    };

    /// Releases the text.
    pub fn deinit(self: *Back, gpa: Allocator) void {
        gpa.free(self.text);
    }
};

const Job = struct {
    gpa: Allocator,
    env: Env,
    what: What,
    text: []u8,

    fn run(raw: *anyopaque, io: Io) Event {
        const self: *Job = @ptrCast(@alignCast(raw));
        const gpa = self.gpa;
        defer {
            gpa.free(self.text);
            gpa.destroy(self);
        }
        var back: Back = .{ .what = self.what, .how = .broken };
        self.edit(io, &back) catch |err| log.warn("the editor could not be used: {t}", .{err});
        return .{ .lent = back };
    }

    fn edit(self: *const Job, io: Io, back: *Back) !void {
        var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var args: [max_args + 1][]const u8 = undefined;
        const n = find(io, self.env, &room, &args) orelse {
            back.how = .nobody;
            return;
        };
        // Editors write other files next to theirs: all of them go with the folder.
        const at = if (self.env.run.len > 0) self.env.run else self.env.tmp;
        const parent = try Dir.openDirAbsolute(io, at, .{ .iterate = true });
        defer parent.close(io);
        sweep(io, parent);
        var name_buf: [64]u8 = undefined;
        const pid: i64 = if (builtin.os.tag == .linux or builtin.os.tag == .macos) std.posix.system.getpid() else 0;
        var salt: [4]u8 = undefined;
        io.random(&salt);
        const name = try std.mem.print(&name_buf, folder ++ "{d}-{x}", .{ pid, &salt });
        try parent.createDir(io, name, .fromMode(0o700));
        defer parent.deleteTree(io, name) catch |err| log.warn("a file of the editor stays in {s}: {t}", .{ at, err });
        const dir = try parent.openDir(io, name, .{});
        defer dir.close(io);
        const file = switch (self.what) {
            .line => "line.md",
            .knowledge => "entry.md",
        };
        try dir.writeFile(io, .{ .sub_path = file, .data = self.text, .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) } });
        const before = (try dir.statFile(io, file, .{})).mtime;

        const whole = try Dir.path.join(self.gpa, &.{ at, name, file });
        defer self.gpa.free(whole);
        args[n] = whole;
        var child = std.process.spawn(io, .{ .argv = args[0 .. n + 1] }) catch |err| {
            log.warn("{s} does not start: {t}", .{ args[0], err });
            back.how = .nobody;
            return;
        };
        const end = try child.wait(io);
        if (!end.success()) {
            back.how = .refused;
            return;
        }
        const text = try dir.readFileAlloc(io, file, self.gpa, .limited(max_text));
        errdefer self.gpa.free(text);
        const after = (try dir.statFile(io, file, .{})).mtime;
        if (after.nanoseconds == before.nanoseconds and std.mem.eql(u8, text, self.text)) {
            self.gpa.free(text);
            back.how = .untouched;
            return;
        }
        back.text = text;
        back.how = .written;
    }
};

/// Lends the terminal to the editor with `text` in it. `.lent` says what comes of it.
pub fn edit(m: *Model, what: What, text: []const u8, ctx: *Ctx) Allocator.Error!void {
    const job = try m.gpa.create(Job);
    errdefer m.gpa.destroy(job);
    job.* = .{ .gpa = m.gpa, .env = m.state.lend, .what = what, .text = try m.gpa.dupe(u8, text) };
    m.speaker.hush(false);
    // tau neither hears nor speaks behind the back of the editor.
    if (m.talking.live) |l| {
        l.quiet();
        if (!m.talking.muted) l.mute(true);
    }
    ctx.loan = .{ .ctx = job, .run = Job.run };
}

/// tau hears again, if it did.
pub fn returned(m: *Model) void {
    if (m.talking.live) |l| if (!m.talking.muted) l.mute(false);
}

/// The first editor that is there, as `args`, which borrow from `env` and `room`.
fn find(io: Io, env: Env, room: []u8, args: *[max_args + 1][]const u8) ?usize {
    for ([_][]const u8{ env.visual, env.editor, "vim", "vi", "nano" }) |said| {
        const n = split(said, args[0..max_args]);
        if (n > 0 and isThere(io, env.path, args[0], room)) return n;
    }
    return null;
}

/// The words of a command. Quotes hold several of them together.
fn split(said: []const u8, args: [][]const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (n < args.len) {
        while (i < said.len and std.ascii.isWhitespace(said[i])) i += 1;
        if (i == said.len) break;
        const quote = said[i] == '"' or said[i] == '\'';
        const from = i + @intFromBool(quote);
        i = if (quote)
            std.mem.findScalarPos(u8, said, from, said[i]) orelse said.len
        else
            std.mem.findAnyPos(u8, said, from, " \t\r\n") orelse said.len;
        args[n] = said[from..i];
        n += 1;
        if (quote and i < said.len) i += 1;
    }
    return n;
}

fn isThere(io: Io, path: []const u8, name: []const u8, room: []u8) bool {
    if (name.len == 0) return false;
    if (std.mem.findScalar(u8, name, '/') != null) {
        Dir.cwd().access(io, name, .{ .execute = true }) catch return false;
        return true;
    }
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |d| {
        const at = std.mem.print(room, "{s}/{s}", .{ d, name }) catch continue;
        Dir.cwd().access(io, at, .{ .execute = true }) catch continue;
        return true;
    }
    return false;
}

/// Deletes what a tau that was killed left there.
fn sweep(io: Io, parent: Dir) void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return;
    var it = parent.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory or !std.mem.startsWith(u8, e.name, folder)) continue;
        const rest = e.name[folder.len..];
        const pid = std.fmt.parseInt(std.posix.pid_t, rest[0 .. std.mem.findScalar(u8, rest, '-') orelse rest.len], 10) catch continue;
        if (std.posix.errno(std.posix.system.kill(pid, @fromBackingInt(0))) != .SRCH) continue;
        parent.deleteTree(io, e.name) catch |err| log.debug("left there: {t}", .{err});
    }
}

/// Opens the line one is writing.
pub fn editLine(m: *Model, ctx: *Ctx) Allocator.Error!void {
    const text = try m.editor.expandPromptAlloc(m.gpa);
    defer m.gpa.free(text);
    try edit(m, .line, text, ctx);
}

/// Puts the text back in the line. What was dictated and is still there stays known as such.
pub fn takeLine(m: *Model, back: *const Back) Allocator.Error!void {
    if (back.how == .untouched) return;
    if (back.how != .written) return m.setToast(if (back.how == .refused) .info else .err, if (back.how == .refused) "The editor gave up, the line is as it was" else back.how.words());
    const old = try m.editor.expandPromptAlloc(m.gpa);
    defer m.gpa.free(old);
    var was = try m.editor.expandSpokenAlloc(m.gpa);
    defer was.deinit(m.gpa);
    const text = std.mem.trimEnd(u8, back.text, " \t\r\n");
    var kept: std.ArrayList(tui.widgets.passages.Passage) = .empty;
    defer kept.deinit(m.gpa);
    var from: usize = 0;
    for (was.list.items) |p| {
        const at = std.mem.findPos(u8, text, from, old[p.start..p.end]) orelse continue;
        from = at + p.end - p.start;
        try kept.append(m.gpa, .{ .start = at, .end = from });
    }
    try m.editor.setWords(m.gpa, text, kept.items);
}

test "the first editor that is there is taken, with its arguments" {
    const io = std.testing.io;
    var args: [max_args + 1][]const u8 = undefined;
    var room: [512]u8 = undefined;
    try std.testing.expectEqual(3, split("  'my editor' -f --wait ", args[0..max_args]));
    try std.testing.expectEqualStrings("my editor", args[0]);
    try std.testing.expectEqualStrings("--wait", args[2]);
    try std.testing.expectEqual(2, find(io, .{ .visual = "no-such-editor -x", .editor = "sh -c", .path = "/usr/bin:/bin" }, &room, &args).?);
    try std.testing.expectEqualStrings("sh", args[0]);
    try std.testing.expectEqual(null, find(io, .{ .editor = "/no/such", .path = "/no" }, &room, &args));
}
