//! Per-agent (`AgentSpace`) and per-group (`GroupSpace`) RAM workspace containers for `VoidFS` (`#20`).

const std = @import("std");
const bucket = @import("bucket.zig");
const store = @import("store.zig");

const Allocator = std.mem.Allocator;
const FileBucket = bucket.FileBucket;
const SignedMsg = bucket.SignedMsg;

/// Default per-agent `/void/self/scratch/` quota (4 MiB).
pub const default_scratch_bytes: usize = 4 << 20;
/// Default per-group `/void/groups/<gid>/shared/` quota (8 MiB).
pub const default_group_bytes: usize = 8 << 20;
/// Default maximum files per bucket.
pub const default_max_files: usize = 64;
/// Default maximum single file size (512 KiB).
pub const default_max_file_bytes: usize = 512 * 1024;

/// Per-agent RAM workspace inside `VoidFS`.
pub const AgentSpace = struct {
    id: []u8,
    status_text: []u8,
    permissions_text: []u8,
    compaction_text: []u8,
    loop_text: []u8,
    cron_text: []u8,
    result_text: []u8,
    scratch: FileBucket,
    inbox: std.ArrayList(SignedMsg) = .empty,
    next_inbox_seq: u64 = 1,
    values: store.ValueStore,

    /// Allocates and initializes an empty `AgentSpace` for `id`.
    pub fn init(gpa: Allocator, id: []const u8) Allocator.Error!AgentSpace {
        const id_dup = try gpa.dupe(u8, id);
        errdefer gpa.free(id_dup);
        const st = try gpa.dupe(u8, "phase: idle\n");
        errdefer gpa.free(st);
        const perm = try gpa.dupe(u8, "profile: workspace\n");
        errdefer gpa.free(perm);
        const comp = try gpa.dupe(u8, "compactions: 0\n");
        errdefer gpa.free(comp);
        const lp = try gpa.dupe(u8, "status: idle\n");
        errdefer gpa.free(lp);
        const cr = try gpa.dupe(u8, "jobs: 0\n");
        errdefer gpa.free(cr);
        const res = try gpa.dupe(u8, "");
        errdefer gpa.free(res);
        return .{
            .id = id_dup,
            .status_text = st,
            .permissions_text = perm,
            .compaction_text = comp,
            .loop_text = lp,
            .cron_text = cr,
            .result_text = res,
            .scratch = .{
                .max_files = default_max_files,
                .max_file_bytes = default_max_file_bytes,
                .max_total_bytes = default_scratch_bytes,
            },
            .values = store.ValueStore.init(gpa, store.default_max_bindings, store.default_max_store_bytes),
        };
    }

    /// Releases all buffers, scratch files, inbox messages, and persistent bindings.
    pub fn deinit(self: *AgentSpace, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.status_text);
        gpa.free(self.permissions_text);
        gpa.free(self.compaction_text);
        gpa.free(self.loop_text);
        gpa.free(self.cron_text);
        gpa.free(self.result_text);
        self.scratch.deinit(gpa);
        for (self.inbox.items) |*m| m.deinit(gpa);
        self.inbox.deinit(gpa);
        self.values.deinit();
    }
};

/// Shared multi-agent workspace mounted at `/void/groups/<gid>/`.
pub const GroupSpace = struct {
    id: []u8,
    owner: []u8,
    members: std.ArrayList([]u8) = .empty,
    board: std.ArrayList(SignedMsg) = .empty,
    next_board_seq: u64 = 1,
    shared: FileBucket,

    /// Allocates and initializes a shared `GroupSpace` owned by `owner`.
    pub fn init(gpa: Allocator, id: []const u8, owner: []const u8) Allocator.Error!GroupSpace {
        const id_dup = try gpa.dupe(u8, id);
        errdefer gpa.free(id_dup);
        const ow_dup = try gpa.dupe(u8, owner);
        errdefer gpa.free(ow_dup);
        var members: std.ArrayList([]u8) = .empty;
        errdefer {
            for (members.items) |m| gpa.free(m);
            members.deinit(gpa);
        }
        try members.append(gpa, try gpa.dupe(u8, owner));
        return .{
            .id = id_dup,
            .owner = ow_dup,
            .members = members,
            .shared = .{
                .max_files = default_max_files,
                .max_file_bytes = default_max_file_bytes,
                .max_total_bytes = default_group_bytes,
            },
        };
    }

    /// Releases member list, board posts, and shared scratch files.
    pub fn deinit(self: *GroupSpace, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.owner);
        for (self.members.items) |m| gpa.free(m);
        self.members.deinit(gpa);
        for (self.board.items) |*p| p.deinit(gpa);
        self.board.deinit(gpa);
        self.shared.deinit(gpa);
    }

    /// Returns true if `agent_id` is the group owner or a registered member.
    pub fn isMember(self: *const GroupSpace, agent_id: []const u8) bool {
        if (std.mem.eql(u8, self.owner, agent_id)) return true;
        for (self.members.items) |m| {
            if (std.mem.eql(u8, m, agent_id)) return true;
        }
        return false;
    }
};
