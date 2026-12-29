//! What tau may use in `tau chat`: its own tools, and the MCP servers the daemon lists for the
//! folder. The choice is kept as the daemon takes it, in `allowed_tools`: no name is known here.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat = @import("chat.zig");
const chat_stream = @import("chat_stream.zig");
const chat_talk = @import("chat_talk.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const Queue = std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));
const Option = tui.widgets.dropdown.Option;

/// All the tools of a server, in `allowed_tools`.
const prefix = "mcp:";
/// Servers shown in the list, at most.
pub const max_servers = 24;
const max_title = 24;
const max_hint = 44;

/// One MCP server.
pub const Server = struct {
    name: []const u8,
    /// As it is shown.
    title: []const u8,
    hint: []const u8 = "",
    /// Why it does not start.
    trouble: []const u8 = "",
};

/// What there is in the folder of the thread.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    /// The tools that are not of a server.
    own: []const []const u8 = &.{},
    servers: []const Server = &.{},
    /// Servers only `eval` reaches: the daemon knows their names, the choice changes nothing for them.
    hidden: []const []const u8 = &.{},

    /// Releases every text.
    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }
};

/// What was listed last.
pub const Toolbox = struct {
    known: ?Snapshot = null,
    /// Nothing asks for it again until this is false.
    fresh: bool = false,
    /// The servers were started once in this folder: only then do they say who they are.
    started: bool = false,

    /// Releases the list.
    pub fn deinit(self: *Toolbox) void {
        if (self.known) |*k| k.deinit();
    }

    /// The thread works in another folder, which has other servers.
    pub fn moved(self: *Toolbox) void {
        self.fresh = false;
        self.started = false;
    }

    /// The servers one can choose.
    pub fn servers(self: *const Toolbox) []const Server {
        return if (self.known) |k| k.servers[0..@min(k.servers.len, max_servers)] else &.{};
    }
};

/// Which of its own tools tau has.
pub const Base = enum { all, read, none, some };

/// Asks the daemon when the list is old. The servers are started when one looks at them (`open`),
/// as the next turn would.
pub fn refresh(m: *Model, ctx: *Ctx, open: bool) void {
    const box = &m.toolbox;
    const start = open and !box.started;
    if ((box.fresh and !start) or !m.enable_network) return;
    box.fresh = true;
    if (start) box.started = true;
    const cwd = m.gpa.dupe(u8, m.state.folder()) catch return;
    ctx.spawn(fetchWorker, .{ m.gpa, ctx.io, m.state.endpoint, cwd, start, ctx.queue }) catch |err| {
        m.gpa.free(cwd);
        log.debug("tools not asked for: {t}", .{err});
    };
}

/// Keeps a new list. A server that is gone leaves the choice: the daemon refuses its name.
pub fn take(m: *Model, snap: Snapshot) Allocator.Error!void {
    m.toolbox.deinit();
    m.toolbox.known = snap;
    const csv = m.state.allowed_tools_csv orelse return;
    var kept: std.ArrayList(u8) = .empty;
    defer kept.deinit(m.gpa);
    var gone: []const u8 = "";
    var it = std.mem.tokenizeAny(u8, csv, ", \t");
    while (it.next()) |name| {
        if (isUnknown(&snap, name)) gone = name[prefix.len..] else try add(m.gpa, &kept, name);
    }
    if (gone.len == 0) return;
    var buf: [120]u8 = undefined;
    m.setToast(.warning, std.mem.print(&buf, "{s} is not there any more", .{protocol.truncateUtf8(gone, 80)}) catch "A server is not there any more");
    try set(m, kept.items);
    try chat_talk.settle(m);
}

/// The first server named in `csv` that the daemon does not have; nothing while that is not known.
pub fn unknownIn(m: *const Model, csv: []const u8) ?[]const u8 {
    const snap = if (m.toolbox.known) |*k| k else return null;
    var it = std.mem.tokenizeAny(u8, csv, ", \t");
    while (it.next()) |name| if (isUnknown(snap, name)) return name[prefix.len..];
    return null;
}

fn isUnknown(snap: *const Snapshot, name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    for (snap.servers) |s| if (std.mem.eql(u8, s.name, name[prefix.len..])) return false;
    for (snap.hidden) |s| if (std.mem.eql(u8, s, name[prefix.len..])) return false;
    return true;
}

/// Whether tau may use the server.
fn isOn(st: *const chat.ChatState, s: Server) bool {
    if (st.tool_mode) |mode| if (std.mem.eql(u8, mode, "none")) return false;
    var it = std.mem.tokenizeAny(u8, st.allowed_tools_csv orelse return true, ", \t");
    while (it.next()) |name| if (isOf(name, s)) return true;
    return false;
}

fn isOf(name: []const u8, s: Server) bool {
    return std.mem.startsWith(u8, name, prefix) and std.mem.eql(u8, name[prefix.len..], s.name);
}

/// Which of its own tools it has now.
pub fn base(m: *const Model) Base {
    const st = m.state;
    if (st.tool_mode) |mode| if (std.mem.eql(u8, mode, "none")) return .none;
    const csv = st.allowed_tools_csv orelse return .all;
    var own: usize = 0;
    var reads = false;
    var it = std.mem.tokenizeAny(u8, csv, ", \t");
    while (it.next()) |name| {
        if (std.mem.startsWith(u8, name, prefix)) continue;
        own += 1;
        reads = std.mem.eql(u8, name, "read");
    }
    if (own == 1 and reads) return .read;
    const known = m.toolbox.known orelse return .some;
    return if (own > 0 and has(csv, known.own)) .all else .some;
}

/// Every one of `names` is in the list.
fn has(csv: []const u8, names: []const []const u8) bool {
    for (names) |n| {
        var it = std.mem.tokenizeAny(u8, csv, ", \t");
        while (it.next()) |x| {
            if (std.mem.eql(u8, x, n)) break;
        } else return false;
    }
    return true;
}

/// The part of the sentence, for what is not one of the three usual ways. Written in `buf`.
pub fn words(m: *const Model, buf: []u8) ?[]const u8 {
    var on: usize = 0;
    var last_on: []const u8 = "";
    var last_off: []const u8 = "";
    const all = m.toolbox.servers();
    for (all) |s| {
        const title = tui.unicode.truncateToWidth(s.title, max_title).slice;
        if (isOn(m.state, s)) {
            on += 1;
            last_on = title;
        } else last_off = title;
    }
    const off = all.len - on;
    const b = base(m);
    if (b == .some and hasOwn(m)) return "uses some tools";
    const lead: []const u8, const n, const one = switch (b) {
        .none => return null,
        .all => .{ "uses every tool but", off, last_off },
        .read => .{ "reads files and uses", on, last_on },
        .some => .{ "only uses", on, last_on },
    };
    if (n == 0) return null;
    return (if (n == 1) std.mem.print(buf, "{s} {s}", .{ lead, one }) else std.mem.print(buf, "{s} {d} servers", .{ lead, n })) catch lead;
}

/// tau has tools of its own, for the files of a folder.
pub fn reachesFiles(m: *const Model) bool {
    return base(m) != .none and hasOwn(m);
}

fn hasOwn(m: *const Model) bool {
    var it = std.mem.tokenizeAny(u8, m.state.allowed_tools_csv orelse return true, ", \t");
    while (it.next()) |name| if (!std.mem.startsWith(u8, name, prefix)) return true;
    return false;
}

/// The servers, as rows of the list: each goes on and off alone. Returns how many there are.
pub fn options(m: *const Model, out: []Option) usize {
    const all = m.toolbox.servers();
    const n = @min(out.len, all.len);
    for (all[0..n], out[0..n]) |s, *o| o.* = .{ .name = s.title, .hint = s.hint, .note = s.trouble, .on = isOn(m.state, s), .many = true };
    return n;
}

/// Lets tau use the server `i`, or takes it back.
pub fn toggle(m: *Model, i: usize) Allocator.Error!void {
    const st = m.state;
    const known = if (m.toolbox.known) |*k| k else return;
    const it_is = m.toolbox.servers()[i];
    const was = isOn(st, it_is);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(m.gpa);
    if (base(m) == .none) {
        // Nothing yet: this server alone.
    } else if (st.allowed_tools_csv) |csv| {
        var it = std.mem.tokenizeAny(u8, csv, ", \t");
        while (it.next()) |name| if (!isOf(name, it_is)) try add(m.gpa, &list, name);
    } else {
        for (known.own) |name| try add(m.gpa, &list, name);
        for (known.servers) |s| if (!std.mem.eql(u8, s.name, it_is.name)) try addServer(m.gpa, &list, s.name);
    }
    if (!was) try addServer(m.gpa, &list, it_is.name);
    try set(m, list.items);
    // Everything is on again: what comes later will be too.
    if (base(m) == .all) for (known.servers) |s| {
        if (!isOn(st, s)) return;
    } else try st.setOwnedOpt(&st.allowed_tools_csv, null);
}

fn set(m: *Model, csv: []const u8) Allocator.Error!void {
    const st = m.state;
    try st.setOwnedOpt(&st.tool_mode, if (csv.len == 0) "none" else null);
    try st.setOwnedOpt(&st.allowed_tools_csv, if (csv.len == 0) null else csv);
}

fn add(gpa: Allocator, list: *std.ArrayList(u8), name: []const u8) Allocator.Error!void {
    if (list.items.len > 0) try list.append(gpa, ',');
    try list.appendSlice(gpa, name);
}

fn addServer(gpa: Allocator, list: *std.ArrayList(u8), name: []const u8) Allocator.Error!void {
    try add(gpa, list, prefix);
    try list.appendSlice(gpa, name);
}

fn fetchWorker(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, cwd: []u8, start: bool, queue: *Queue) void {
    defer gpa.free(cwd);
    var snap: Snapshot = .{ .arena = .init(gpa) };
    fill(&snap, io, endpoint, cwd, start) catch |err| {
        log.debug("tools not read: {t}", .{err});
        snap.deinit();
        return;
    };
    queue.putOneUncancelable(io, .{ .custom = .{ .toolbox = snap } }) catch snap.deinit();
}

const Listed = struct {
    servers: []const struct {
        name: []const u8,
        title: ?[]const u8 = null,
        description: ?[]const u8 = null,
        mode: []const u8 = "",
        state: []const u8 = "",
        @"error": ?[]const u8 = null,
    } = &.{},
};

fn fill(snap: *Snapshot, io: std.Io, endpoint: protocol.Endpoint, cwd: []const u8, start: bool) !void {
    const a = snap.arena.allocator();
    const enc = try protocol.urlEncode(a, cwd);
    const own = try http.getLeaky(protocol.ToolsResponse, a, io, endpoint, try a.print("/tools?cwd={s}", .{enc}));
    const names = try a.alloc([]const u8, own.tools.len);
    for (names, own.tools) |*n, t| n.* = t.name;
    snap.own = names;
    try fillServers(snap, try http.getLeaky(Listed, a, io, endpoint, try a.print("/mcp?cwd={s}{s}", .{ enc, if (start) "&start=1" else "" })));
}

fn fillServers(snap: *Snapshot, listed: Listed) Allocator.Error!void {
    const a = snap.arena.allocator();
    var servers: std.ArrayList(Server) = .empty;
    errdefer servers.deinit(a);
    var hidden: std.ArrayList([]const u8) = .empty;
    errdefer hidden.deinit(a);
    for (listed.servers) |s| {
        if (std.mem.eql(u8, s.mode, "eval")) {
            try hidden.append(a, s.name);
            continue;
        }
        const failed = std.mem.eql(u8, s.state, "failed");
        try servers.append(a, .{
            .name = s.name,
            .title = if (s.title) |t| (if (t.len > 0) t else s.name) else s.name,
            .hint = tui.unicode.truncateToWidth(firstLine(s.description orelse ""), max_hint).slice,
            .trouble = if (failed) try a.print("It does not start. {s}", .{firstLine(s.@"error" orelse "")}) else "",
        });
    }
    snap.servers = servers.items;
    snap.hidden = hidden.items;
}

fn firstLine(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    return t[0 .. std.mem.findScalar(u8, t, '\n') orelse t.len];
}

test "each server goes on and off by itself, and one that is gone leaves the choice" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-tools");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    const servers = [_]Server{ .{ .name = "a", .title = "Alpha", .hint = "finds things" }, .{ .name = "b", .title = "b", .trouble = "It does not start. no such program" } };
    const own = [_][]const u8{ "read", "bash" };
    _ = try harness.send(.{ .custom = .{ .toolbox = .{ .arena = .init(gpa), .own = &own, .servers = &servers, .hidden = &.{"c"} } } });
    try mock.expectOnPage(gpa, &harness, &.{"uses every tool, "});
    _ = try harness.feedBytes("\t\r");
    try mock.expectOnPage(gpa, &harness, &.{ "■ uses every tool", "■ Alpha", "finds things", "■ b" });

    // The list stays open while one goes through the servers.
    _ = try harness.feedBytes("\x1b[B\x1b[B\x1b[B\r");
    try std.testing.expectEqualStrings("read,bash,mcp:b", state.allowed_tools_csv.?);
    try mock.expectOnPage(gpa, &harness, &.{ "uses every tool but Alpha", "□ Alpha" });
    _ = try harness.feedBytes("\x1b[B");
    try mock.expectOnPage(gpa, &harness, &.{"It does not start. no such program"});
    _ = try harness.feedBytes("\r");
    try mock.expectOnPage(gpa, &harness, &.{"uses every tool but 2 servers"});
    _ = try harness.feedBytes(" \x1b[A ");
    try std.testing.expectEqual(null, state.allowed_tools_csv);
    try std.testing.expect(model.menu.open);

    _ = try harness.feedBytes("\x1b[A\x1b[A\r");
    try std.testing.expectEqualStrings("read", state.allowed_tools_csv.?);
    _ = try harness.feedBytes("\r\x1b[B\x1b[B\r");
    try mock.expectOnPage(gpa, &harness, &.{ "reads files and uses Alpha", "■ only reads files" });
    try std.testing.expectEqual(null, unknownIn(&model, "read,mcp:c"));
    try std.testing.expectEqualStrings("z", unknownIn(&model, "read,mcp:z").?);

    _ = try harness.send(.{ .custom = .{ .toolbox = .{ .arena = .init(gpa), .own = &own } } });
    try std.testing.expectEqualStrings("read", state.allowed_tools_csv.?);
    try mock.expectOnPage(gpa, &harness, &.{"a is not there any more"});
    _ = try harness.send(.{ .custom = .{ .toolbox = .{ .arena = .init(gpa), .own = &own, .servers = &servers } } });
    _ = try harness.feedBytes("\x1b");
    _ = try harness.feedBytes("\r\x1b[B\r\r\x1b[B\x1b[B\r");
    try std.testing.expectEqualStrings("mcp:b", state.allowed_tools_csv.?);
    try mock.expectOnPage(gpa, &harness, &.{"only uses b"});
    _ = try harness.feedBytes("\r");
    try std.testing.expectEqualStrings("none", state.tool_mode.?);
}
