//! What `tau chat` remembers of a conversation: entries, and inside an answer the thoughts,
//! actions, questions and words in the order they came, each with the time it took.

const std = @import("std");
const protocol = @import("protocol");
const chat_facts = @import("chat_facts.zig");

const Allocator = std.mem.Allocator;

/// One picture inside a conversation entry.
pub const EntryImage = struct {
    image_id: u32 = 0,
    px_w: u32 = 0,
    px_h: u32 = 0,
    label: []u8 = &.{},
    state: State = .ready,
    /// The drawing `index` of the action `call_id`: a new version takes the same place.
    call_id: []u8 = &.{},
    /// Block of that action: some engines give the same name to an action of each step.
    block: usize = 0,
    index: u32 = 0,
    /// Where the session keeps it: `media:…`, or `artifact:…` for the one that was kept in the end.
    src: []u8 = &.{},
    /// Small copy, for a terminal that shows no image.
    mosaic: ?protocol.png.RgbImage = null,
    /// Retained PNG bytes so the image can be re-uploaded cleanly if scrolled off-screen & back on Ghostty.
    png_bytes: []u8 = &.{},
    needs_reupload: bool = false,

    /// Whether it can be shown.
    /// `waited`: its place is kept, in its format, until something of it can be seen.
    pub const State = enum { ready, coming, lost, waited };

    /// It is the result, chosen among all those that were drawn.
    pub fn isKept(self: EntryImage) bool {
        return std.mem.startsWith(u8, self.src, "artifact:");
    }

    /// Frees the owned texts and pixels.
    pub fn deinit(self: *EntryImage, gpa: Allocator) void {
        gpa.free(self.label);
        gpa.free(self.call_id);
        gpa.free(self.src);
        gpa.free(self.png_bytes);
        if (self.mosaic) |*m| m.deinit(gpa);
    }
};

/// What an action does, said in one short phrase by `chat_steps`.
pub const Act = enum {
    change,
    read,
    look,
    know,
    learn,
    web,
    page,
    send_out,
    check_on,
    explore,
    draw,
    retouch,
    polish,
    blend,
    plan,
    check,
    compare,
    refer,
    keep,
    view,
    scratch,
    command,
    other,

    /// Whether its result is a picture to show.
    pub fn draws(self: Act) bool {
        return switch (self) {
            .draw, .retouch, .polish, .blend => true,
            .change, .read, .look, .know, .learn, .web, .page, .send_out, .check_on, .explore => false,
            .plan, .check, .compare, .refer, .keep, .view, .scratch, .command, .other => false,
        };
    }
};

/// The tools of tau-imagine.
const picture_tools: std.StaticStringMap(Act) = .initComptime(.{
    .{ "generate_image", .draw },
    .{ "edit_image", .retouch },
    .{ "refine_image", .polish },
    .{ "compose_layers", .blend },
    .{ "merge_candidates", .blend },
    .{ "set_plan", .plan },
    .{ "audit_image", .check },
    .{ "inspect_region", .view },
    .{ "compare_images", .compare },
    .{ "search_reference", .refer },
    .{ "finish_imagine", .keep },
});

/// The number tau-imagine gave to each picture of a group. 0: none.
pub const Versions = [8]u32;

/// One action of the model, reduced to what the screen shows.
pub const ToolCall = struct {
    call_id: []u8,
    name: []u8,
    /// File, address or command, on one line.
    target: []u8,
    /// The program that was run, when there is one.
    code: []u8,
    lang: Lang,
    step: protocol.StepKind,
    act: Act,
    exit_code: ?i32 = null,
    /// The format it asks for, when it draws.
    aspect: Aspect = .{},
    /// The versions it made, once it is over.
    versions: Versions = @splat(0),

    /// Proportions of a picture. `keeps`: it starts from another one, which has its own.
    pub const Aspect = struct {
        w: u16 = 0,
        h: u16 = 0,
        keeps: bool = false,

        /// Reads `16:9`; anything else is not known.
        pub fn parse(text: []const u8) Aspect {
            const w, const h = std.mem.cutScalar(u8, text, ':') orelse return .{};
            return .{ .w = std.fmt.parseInt(u16, w, 10) catch return .{}, .h = std.fmt.parseInt(u16, h, 10) catch return .{} };
        }
    };

    /// How to color `code`.
    pub const Lang = enum { none, sh, lisp, json, diff };

    /// Longest program kept: more than a screen of it says nothing.
    const max_code = 4000;

    /// Reads the arguments once, so that no redraw has to.
    pub fn init(
        gpa: Allocator,
        call_id: []const u8,
        name: []const u8,
        args_json: []const u8,
        step: protocol.StepKind,
    ) Allocator.Error!ToolCall {
        const Args = struct {
            cmd: ?[]const u8 = null,
            command: ?[]const u8 = null,
            code: ?[]const u8 = null,
            file: ?[]const u8 = null,
            path: ?[]const u8 = null,
            file_path: ?[]const u8 = null,
            filename: ?[]const u8 = null,
            url: ?[]const u8 = null,
            query: ?[]const u8 = null,
            old_text: ?[]const u8 = null,
            new_text: ?[]const u8 = null,
            aspect: ?std.json.Value = null,
            source: ?std.json.Value = null,
            sources: ?std.json.Value = null,
        };
        const parsed: ?std.json.Parsed(Args) = std.json.parseFromSlice(Args, gpa, args_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        defer if (parsed) |p| p.deinit();
        const a: Args = if (parsed) |p| p.value else .{};

        const cmd = a.cmd orelse a.command;
        const target = cmd orelse a.path orelse a.file orelse a.file_path orelse a.filename orelse a.url orelse a.query orelse "";
        const change = if (a.new_text) |new| try difference(gpa, a.old_text orelse "", new) else "";
        defer gpa.free(change);
        const code, const lang: Lang = if (cmd) |c|
            .{ c, .sh }
        else if (change.len > 0)
            .{ change, .diff }
        else if (a.code) |c|
            .{ c, .lisp }
        else if (target.len == 0 and args_json.len > 2)
            .{ args_json, .json }
        else
            .{ "", .none };

        const own_id = try gpa.dupe(u8, call_id);
        errdefer gpa.free(own_id);
        const own_name = try gpa.dupe(u8, name);
        errdefer gpa.free(own_name);
        const own_target = try gpa.dupe(u8, firstLine(if (cmd != null) withoutCd(target) else target));
        errdefer gpa.free(own_target);
        const act = classify(name, step, args_json);
        var aspect: Aspect = if (a.aspect) |v| (if (v == .string) .parse(v.string) else .{}) else .{};
        aspect.keeps = a.source != null or a.sources != null;
        return .{
            .aspect = aspect,
            .call_id = own_id,
            .name = own_name,
            .target = own_target,
            .code = try gpa.dupe(u8, protocol.truncateUtf8(code, max_code)),
            .lang = lang,
            .step = stepOf(name, step),
            .act = act,
        };
    }

    /// What leaves and what comes, each line after its sign; half the room each.
    fn difference(gpa: Allocator, old: []const u8, new: []const u8) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for ([_][]const u8{ old, new }, "-+") |text, sign| {
            const most = protocol.truncateUtf8(std.mem.trimEnd(u8, text, "\r\n"), max_code / 2 - 200);
            if (most.len == 0) continue;
            var it = std.mem.splitScalar(u8, most, '\n');
            while (it.next()) |line| try out.print(gpa, "{c} {s}\n", .{ sign, line });
        }
        return out.toOwnedSlice(gpa);
    }

    /// The kind of an action. The daemon does not know every tool of tau-imagine, and an action
    /// that was cut short has no kind in the session.
    fn stepOf(name: []const u8, step: protocol.StepKind) protocol.StepKind {
        return if (picture_tools.has(name)) .image else step;
    }

    /// Releases the owned texts.
    pub fn deinit(self: *ToolCall, gpa: Allocator) void {
        gpa.free(self.call_id);
        gpa.free(self.name);
        gpa.free(self.target);
        gpa.free(self.code);
    }

    /// Takes the kind the daemon wrote in the session, once it is known.
    pub fn setStep(self: *ToolCall, step: protocol.StepKind) void {
        self.step = stepOf(self.name, step);
        self.act = classify(self.name, step, self.code);
    }

    /// What an action does, from its name, its kind and its arguments.
    pub fn classify(name: []const u8, step: protocol.StepKind, args_json: []const u8) Act {
        const starts = std.mem.startsWith;
        const has = std.mem.find;
        if (picture_tools.get(name)) |act| return act;
        if (starts(u8, name, "mcp_kerr_")) {
            if (std.mem.endsWith(u8, name, "_propose")) {
                const only_looks = has(u8, args_json, "\"list_") != null or has(u8, args_json, "\"read_") != null;
                return if (only_looks) .know else .learn;
            }
            return .know;
        }
        if (std.mem.eql(u8, name, "bash")) return if (step == .search) .look else .command;
        if (std.mem.eql(u8, name, "eval")) return if (step == .image) .draw else .scratch;
        for ([_][]const u8{ "edit", "write", "create", "patch", "apply" }) |p| if (starts(u8, name, p)) return .change;
        if (starts(u8, name, "read")) return .read;
        if (starts(u8, name, "delegate")) return .send_out;
        if (starts(u8, name, "fork_distill") or starts(u8, name, "explore")) return .explore;
        return switch (step) {
            .agent => .check_on,
            .image => if (has(u8, name, "audit") != null or has(u8, name, "inspect") != null) .view else .draw,
            .web => if (has(u8, name, "search") != null or has(u8, name, "searx") != null) .web else .page,
            .search => .look,
            .read => .read,
            .edit => .change,
            .think, .run, .ask, .answer, .other => .other,
        };
    }
};

/// How a question to the person ended.
pub const Decision = enum {
    waiting,
    once,
    session,
    project,
    refused,
    late,

    /// Reads the decision the daemon sends (`allow_once`, `deny`, `timeout`…).
    pub fn parse(raw: []const u8) Decision {
        const table = [_]struct { []const u8, Decision }{
            .{ "allow_once", .once },
            .{ "allow_session", .session },
            .{ "allow_project", .project },
            .{ "timeout", .late },
        };
        for (table) |t| if (std.mem.eql(u8, raw, t[0])) return t[1];
        return .refused;
    }
};

/// One chronologically ordered block inside an assistant `ChatEntry`.
pub const EntryBlock = struct {
    kind: Kind,
    /// Thought, words, output of the action, or the reason given with a decision.
    body: std.ArrayList(u8) = .empty,
    /// Set for `.tool`.
    call: ?ToolCall = null,
    /// Meaningful for `.ask`.
    decision: Decision = .waiting,
    /// When it began, on the clock of the interface; `null` once it is over.
    since_ms: ?i64 = null,
    /// How long it took, once it is over.
    ms: u64 = 0,

    /// Block kind rendered in exact stream/history arrival order.
    pub const Kind = enum {
        thought,
        tool,
        text,
        /// A permission asked to the person.
        ask,
        /// What the person said while tau worked.
        note,
    };

    /// Time spent so far.
    pub fn elapsed(self: *const EntryBlock, now_ms: i64) u64 {
        const since = self.since_ms orelse return self.ms;
        return self.ms + @as(u64, @intCast(@max(0, now_ms - since)));
    }

    fn close(self: *EntryBlock, now_ms: i64) void {
        self.ms = self.elapsed(now_ms);
        self.since_ms = null;
    }

    /// Releases owned buffers.
    pub fn deinit(self: *EntryBlock, gpa: Allocator) void {
        self.body.deinit(gpa);
        if (self.call) |*c| c.deinit(gpa);
    }
};

/// What an agent brings back, without the line that tells tau what to do with it. `null` when there
/// is no such line. Threads from before the daemon named the source of a message have only this.
pub fn agentReport(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "[async task ")) return null;
    const head = std.mem.findScalar(u8, text, '\n') orelse return "";
    return text[head + 1 ..];
}

/// One chat conversation entry stored in `ChatTuiModel`.
pub const ChatEntry = struct {
    role: Role,
    /// Flat message text for `.user` and `.system` entries.
    text: std.ArrayList(u8) = .empty,
    /// Chronologically ordered blocks for `.assistant` entries.
    blocks: std.ArrayList(EntryBlock) = .empty,
    /// Technical line, shown with the steps.
    meta: std.ArrayList(u8) = .empty,
    stop_warning: std.ArrayList(u8) = .empty,
    /// Why the turn could not go on.
    trouble: std.ArrayList(u8) = .empty,
    thinking_budget_hit: bool = false,
    /// Zero or more images rendered inline inside this feed entry.
    images: std.ArrayList(EntryImage) = .empty,

    /// Message origin role.
    pub const Role = enum {
        user,
        assistant,
        system,
        shell,
    };

    /// Longest output kept of one action: its end, where the result is.
    pub const max_output = 4000;

    /// Appends a streaming reasoning delta to the active `.thought` block or opens a new one.
    pub fn appendThought(self: *ChatEntry, gpa: Allocator, delta: []const u8, now_ms: i64) Allocator.Error!void {
        if (delta.len == 0) return;
        const blk = try self.ensureTailBlock(gpa, .thought, now_ms);
        try blk.body.appendSlice(gpa, delta);
    }

    /// Appends a streaming text delta to the active `.text` block or opens a new one.
    pub fn appendText(self: *ChatEntry, gpa: Allocator, delta: []const u8, now_ms: i64) Allocator.Error!void {
        if (delta.len == 0) return;
        const blk = try self.ensureTailBlock(gpa, .text, now_ms);
        try blk.body.appendSlice(gpa, delta);
    }

    /// Opens a block for an action. Takes ownership of `call`.
    pub fn startTool(self: *ChatEntry, gpa: Allocator, call: ToolCall, now_ms: i64) Allocator.Error!void {
        var own = call;
        errdefer own.deinit(gpa);
        if (own.call_id.len > 0 and self.isAnnounced(own.call_id)) {
            own.deinit(gpa);
            return;
        }
        self.settleWords(now_ms);
        try self.blocks.append(gpa, .{ .kind = .tool, .call = own, .since_ms = now_ms });
    }

    /// The same call may be announced twice: when it starts, then when it is handed to us. Once it is
    /// over, or tau went on, the name is free: some engines count from one again at each step.
    fn isAnnounced(self: *const ChatEntry, call_id: []const u8) bool {
        const at = self.callAt(call_id) orelse return false;
        for (self.blocks.items[at + 1 ..]) |b| if (b.kind != .tool and b.kind != .ask) return false;
        return self.blocks.items[at].call.?.exit_code == null;
    }

    /// Closes the action `call_id` (the latest open one when it has no id) with its result.
    pub fn endTool(
        self: *ChatEntry,
        gpa: Allocator,
        call_id: []const u8,
        output: []const u8,
        exit_code: i32,
        now_ms: i64,
    ) Allocator.Error!void {
        const blk = self.findCall(call_id) orelse return;
        blk.call.?.exit_code = exit_code;
        if (blk.call.?.act.draws()) blk.call.?.versions = chat_facts.versionsIn(output);
        if (blk.since_ms != null) blk.close(now_ms);
        const tail = std.mem.trimEnd(u8, output, " \t\r\n");
        blk.body.clearRetainingCapacity();
        try blk.body.appendSlice(gpa, lastBytes(tail, max_output));
    }

    /// The action with this id; the latest one without a result when it has none.
    pub fn findCall(self: *ChatEntry, call_id: []const u8) ?*EntryBlock {
        return &self.blocks.items[self.callAt(call_id) orelse return null];
    }

    fn callAt(self: *const ChatEntry, call_id: []const u8) ?usize {
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const blk = &self.blocks.items[i];
            const call = blk.call orelse continue;
            if (call_id.len == 0 and call.exit_code == null) return i;
            if (call_id.len > 0 and std.mem.eql(u8, call.call_id, call_id)) return i;
        }
        return null;
    }

    /// What was said to tau: words of the user, or what came back with an agent.
    pub fn fromSaid(gpa: Allocator, text: []const u8, agent: bool) Allocator.Error!ChatEntry {
        var e: ChatEntry = .{ .role = if (agent) .system else .user };
        errdefer e.deinit(gpa);
        if (agent) {
            const line = std.mem.trim(u8, agentReport(text) orelse text, " \t\r\n");
            try e.text.print(gpa, "An agent came back\n{s}", .{line[0 .. std.mem.findScalar(u8, line, '\n') orelse line.len]});
        } else try e.text.appendSlice(gpa, text);
        return e;
    }

    /// Keeps the place of a picture that will be fetched from `src`.
    pub fn awaitImage(self: *ChatEntry, gpa: Allocator, src: []const u8) Allocator.Error!void {
        const own = try gpa.dupe(u8, src);
        errdefer gpa.free(own);
        try self.images.append(gpa, .{ .state = .coming, .src = own });
    }

    /// The same for the pictures an action drew, in their order.
    pub fn awaitDrawn(self: *ChatEntry, gpa: Allocator, call_id: []const u8, srcs: []const []const u8) Allocator.Error!void {
        for (srcs, 0..) |src, i| {
            try self.awaitImage(gpa, src);
            const img = &self.images.items[self.images.items.len - 1];
            img.block = self.callAt(call_id) orelse 0;
            img.index = @intCast(i);
        }
    }

    /// The place of the drawing `index` of `call_id`, made when it is new.
    pub fn drawingPlace(self: *ChatEntry, gpa: Allocator, call_id: []const u8, index: u32) Allocator.Error!*EntryImage {
        const block = self.callAt(call_id) orelse 0;
        for (self.images.items) |*img| {
            if (img.index == index and img.block == block and std.mem.eql(u8, img.call_id, call_id)) return img;
        }
        const own = try gpa.dupe(u8, call_id);
        errdefer gpa.free(own);
        try self.images.append(gpa, .{ .call_id = own, .block = block, .index = index });
        return &self.images.items[self.images.items.len - 1];
    }

    /// Keeps the places of the `n` pictures that the action under way draws, when their format is
    /// known: the one it asks for, or `chosen` for the whole thread. An edit follows its source.
    pub fn keepPlaces(self: *ChatEntry, gpa: Allocator, n: u32, chosen: ToolCall.Aspect) Allocator.Error!void {
        const call = (self.findCall("") orelse return).call orelse return;
        const own = call.aspect;
        const f = if (own.keeps) own else if (chosen.w > 0) chosen else own;
        if (f.w == 0 or f.h == 0 or call.call_id.len == 0) return;
        for (0..@min(n, 8)) |i| {
            const img = try self.drawingPlace(gpa, call.call_id, @intCast(i));
            if (img.px_w > 0) continue;
            img.px_w = @as(u32, f.w) * 64;
            img.px_h = @as(u32, f.h) * 64;
            img.state = .waited;
        }
    }

    /// Nothing comes any more for the places that were kept.
    pub fn dropPlaces(self: *ChatEntry, gpa: Allocator) void {
        var i = self.images.items.len;
        while (i > 0) {
            i -= 1;
            if (self.images.items[i].state != .waited) continue;
            var img = self.images.orderedRemove(i);
            img.deinit(gpa);
        }
    }

    /// The drawing `call_id` failed: its last preview is not a picture. Those that were finished stay.
    pub fn dropDrawing(self: *ChatEntry, gpa: Allocator, call_id: []const u8) void {
        const block = self.callAt(call_id) orelse 0;
        var i: usize = 0;
        while (i < self.images.items.len) {
            if (call_id.len == 0 or self.images.items[i].src.len > 0 or self.images.items[i].block != block or !std.mem.eql(u8, self.images.items[i].call_id, call_id)) {
                i += 1;
                continue;
            }
            var img = self.images.orderedRemove(i);
            img.deinit(gpa);
        }
    }

    /// Opens a question to the person.
    pub fn startAsk(self: *ChatEntry, gpa: Allocator, now_ms: i64) Allocator.Error!void {
        // What waits for the answer does not work meanwhile.
        self.settle(now_ms);
        try self.blocks.append(gpa, .{ .kind = .ask, .since_ms = now_ms });
    }

    /// Writes down how the open question ended.
    pub fn endAsk(self: *ChatEntry, gpa: Allocator, decision: Decision, why: []const u8, now_ms: i64) Allocator.Error!void {
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const blk = &self.blocks.items[i];
            if (blk.kind != .ask or blk.decision != .waiting) continue;
            blk.close(now_ms);
            blk.decision = decision;
            if (self.findCall("")) |tool| tool.since_ms = now_ms;
            try blk.body.appendSlice(gpa, why);
            return;
        }
    }

    /// Keeps what the person said while tau worked.
    pub fn addNote(self: *ChatEntry, gpa: Allocator, text: []const u8, now_ms: i64) Allocator.Error!void {
        self.settleWords(now_ms);
        try self.blocks.append(gpa, .{ .kind = .note });
        try self.blocks.items[self.blocks.items.len - 1].body.appendSlice(gpa, text);
    }

    /// Ends everything that was under way: the turn is over.
    pub fn settle(self: *ChatEntry, now_ms: i64) void {
        for (self.blocks.items) |*blk| if (blk.since_ms != null) blk.close(now_ms);
    }

    /// Ends the thought or the words under way. Actions go on: several can run at once.
    fn settleWords(self: *ChatEntry, now_ms: i64) void {
        const last = self.lastBlock() orelse return;
        if ((last.kind == .thought or last.kind == .text) and last.since_ms != null) last.close(now_ms);
    }

    /// The block that came last.
    pub fn lastBlock(self: *ChatEntry) ?*EntryBlock {
        if (self.blocks.items.len == 0) return null;
        return &self.blocks.items[self.blocks.items.len - 1];
    }

    fn ensureTailBlock(self: *ChatEntry, gpa: Allocator, kind: EntryBlock.Kind, now_ms: i64) Allocator.Error!*EntryBlock {
        if (self.lastBlock()) |last| {
            if (last.kind == kind) return last;
        }
        self.settleWords(now_ms);
        try self.blocks.append(gpa, .{ .kind = kind, .since_ms = now_ms });
        return self.lastBlock().?;
    }

    /// Releases all owned buffers.
    pub fn deinit(self: *ChatEntry, gpa: Allocator) void {
        self.text.deinit(gpa);
        for (self.blocks.items) |*blk| blk.deinit(gpa);
        self.blocks.deinit(gpa);
        self.meta.deinit(gpa);
        self.stop_warning.deinit(gpa);
        self.trouble.deinit(gpa);
        for (self.images.items) |*img| img.deinit(gpa);
        self.images.deinit(gpa);
    }
};

fn firstLine(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    return t[0 .. std.mem.findScalar(u8, t, '\n') orelse t.len];
}

fn lastBytes(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var i = s.len - max;
    while (i < s.len and (s[i] & 0xC0) == 0x80) i += 1;
    return s[i..];
}

/// `cd somewhere && make` is `make`: where it runs is the business of the session.
fn withoutCd(cmd: []const u8) []const u8 {
    const t = std.mem.trimStart(u8, cmd, " \t\r\n");
    if (!std.mem.startsWith(u8, t, "cd ")) return t;
    const at = std.mem.find(u8, t, "&&") orelse return t;
    if (std.mem.findScalar(u8, t[0..at], '\n') != null) return t;
    const rest = std.mem.trimStart(u8, t[at + 2 ..], " \t\r\n");
    return if (rest.len > 0) rest else t;
}

test "an answer keeps its blocks in order, with their time and their result" {
    const gpa = std.testing.allocator;
    var e: ChatEntry = .{ .role = .assistant };
    defer e.deinit(gpa);
    try e.appendThought(gpa, "one ", 1000);
    try e.appendThought(gpa, "two", 2000);
    try e.startTool(gpa, try .init(gpa, "c1", "bash", "{\"cmd\":\"cd /tmp/x && make check\\nls\"}", .run), 3000);
    try e.startTool(gpa, try .init(gpa, "c2", "read", "{\"path\":\"a/b.zig\"}", .read), 3000);
    try e.startTool(gpa, try .init(gpa, "c2", "read", "{\"path\":\"a/b.zig\"}", .read), 3500);
    try e.endTool(gpa, "c1", "ok\n", 0, 5000);
    try e.appendText(gpa, "Done.", 6000);
    e.settle(7000);
    try std.testing.expectEqual(4, e.blocks.items.len);
    const b = e.blocks.items;
    try std.testing.expectEqualStrings("one two", b[0].body.items);
    try std.testing.expectEqual(2000, b[0].ms);
    try std.testing.expectEqualStrings("make check", b[1].call.?.target);
    try std.testing.expectEqual(2000, b[1].ms);
    try std.testing.expectEqualStrings("ok", b[1].body.items);
    try std.testing.expectEqual(null, b[2].call.?.exit_code);
    try std.testing.expectEqual(4000, b[2].ms);
    try std.testing.expectEqual(Act.read, b[2].call.?.act);
}

test "an action with the name of one that is over is another action, and so are its pictures" {
    const gpa = std.testing.allocator;
    var e: ChatEntry = .{ .role = .assistant };
    defer e.deinit(gpa);
    for ([_][]const u8{ "The first one:", "Another try:" }) |words| {
        try e.appendText(gpa, words, 0);
        // Announced when it starts, then when it is handed to us.
        for (0..2) |_| try e.startTool(gpa, try .init(gpa, "call_1", "generate_image", "{}", .image), 0);
        for (0..2) |_| _ = try e.drawingPlace(gpa, "call_1", 0);
        try e.endTool(gpa, "call_1", "done", 0, 0);
    }
    try std.testing.expectEqual(4, e.blocks.items.len);
    try std.testing.expectEqualStrings("Another try:", e.blocks.items[2].body.items);
    try std.testing.expectEqual(2, e.images.items.len);
    e.dropDrawing(gpa, "call_1");
    try std.testing.expectEqual(1, e.images.items.len);
    try std.testing.expectEqual(1, e.images.items[0].block);
    // One that was finished before it was stopped.
    e.images.items[0].src = try gpa.dupe(u8, "media:a.png");
    e.dropDrawing(gpa, "call_1");
    try std.testing.expectEqual(1, e.images.items.len);
}

test "arguments that are not JSON still give an action" {
    const gpa = std.testing.allocator;
    var c: ToolCall = try .init(gpa, "", "mcp_thing", "{oops", .other);
    defer c.deinit(gpa);
    try std.testing.expectEqualStrings("", c.target);
    try std.testing.expectEqual(ToolCall.Lang.json, c.lang);
}
