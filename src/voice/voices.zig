//! Canonical built-in TTS voice catalog, hot-reloaded `~/.config/tau/voices.zon`
//! loader, and spoken voice prompts used by `tau daemon` (`GET /voices`,
//! `GET /sessions/:id/voice`, `#76`, `#77`, `#126`).

const std = @import("std");
const robot = @import("robot.zig");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;

/// Metadata for one available TTS voice returned by `GET /voices` and `ready` events.
/// `lang` is the native language of the voice, shown as a hint only (`#126`).
pub const VoiceEntry = struct {
    id: []const u8,
    lang: []const u8,
    label: []const u8,
};

/// Canonical built-in TTS voices used when `~/.config/tau/voices.zon` is absent (`#126`).
pub const catalog = [_]VoiceEntry{
    .{ .id = "amy", .lang = "fr", .label = "Amy" },
    .{ .id = "gaspard", .lang = "fr", .label = "Gaspard" },
    .{ .id = "jm", .lang = "fr", .label = "JM" },
    .{ .id = "siwis", .lang = "fr", .label = "Siwis" },
    .{ .id = "jessica", .lang = "fr", .label = "Jessica" },
    .{ .id = "albion", .lang = "en", .label = "Albion" },
};

/// Default TTS voice identifier.
pub const default_voice: []const u8 = "amy";

/// Per-turn model-only note attached to spoken turns on `GET /sessions/:id/voice`
/// when the session does not already carry a spoken persona (`#82`).
pub const spoken_turn_note: []const u8 =
    "Your reply will be spoken aloud. Reply in the language the user spoke, in natural spoken prose: " ++
    "keep it short (1 to 3 sentences unless they ask for more), with no lists, tables, code blocks, " ++
    "markdown, or emoji. If part of the answer is better read than heard (such as code or a table), " ++
    "say so briefly and offer to write it out.";

/// Default concise spoken voice persona when creating a new voice session.
pub const default_voice_persona: []const u8 =
    \\Tu es tau, un assistant vocal concis, naturel et direct.
    \\Réponds en français parlé clair et bref (1 à 3 phrases), sans markdown, sans blocs de code, sans chemins de fichiers bruts ni symboles techniques (`->`, `<=`) : formule nombres et unités à l'oral.
    \\Tu peux ouvrir une réponse par une balise optionnelle parmi [neutral], [warm], [excited], [calm], [serious] : utilise [calm] si le préfixe [ton vocal: ...] indique frustration ou inquiétude, [warm] ou [excited] sur un élan positif, et [serious] pour un diagnostic technique bref, sans jamais mentionner le préfixe ni commenter l'humeur sur une simple salutation.
    \\Pour 1 à 3 vérifications rapides (lister un dossier, grep, lire 1 ou 2 fichiers précis), appelle bash ou read directement. Réserve delegate_async aux enquêtes multi-fichiers, builds/tests, analyses longues ou réflexions approfondies ; annonce le lancement dans le même tour et ne dis jamais que tu vérifies sans émettre d'appel d'outil.
    \\Si l'utilisateur demande ce que fait un agent en cours, appelle toujours task_status avant de répondre (et message_task pour lui poser une question ou le recadrer). Ne prétends jamais avoir des outils absents (pas d'accès web ni contrôle téléphone).
    \\Si une capture d'écran est jointe, elle montre l'écran actuel de l'utilisateur en direct (avec son curseur).
;

/// Looks up a built-in voice entry by id (case-insensitive).
pub fn findVoice(id: []const u8) ?VoiceEntry {
    for (catalog) |v| {
        if (std.ascii.eqlIgnoreCase(v.id, id)) return v;
    }
    return null;
}

/// JSON response payload for `GET /voices` (`#77`, `#126`).
pub const VoicesResponse = struct {
    voices: []const VoiceEntry = &catalog,
    effects: []const robot.EffectEntry = &robot.effects_catalog,
};

const RawVoiceZonEntry = struct {
    id: []const u8,
    label: []const u8 = "",
    lang: []const u8 = "",
    offered: bool = true,
};

const VoicesZonFile = struct {
    voices: []const RawVoiceZonEntry,
};

/// Releases a slice of owned `VoiceEntry` values created by `VoiceCatalog.snapshotOffered`.
pub fn freeVoiceEntries(gpa: Allocator, entries: []VoiceEntry) void {
    for (entries) |e| {
        gpa.free(e.id);
        gpa.free(e.lang);
        gpa.free(e.label);
    }
    if (entries.len > 0) gpa.free(entries);
}

/// Thread-safe, hot-reloaded voice catalog backed by `~/.config/tau/voices.zon` (`#126`).
///
/// - When `voices.zon` is absent, returns the built-in `catalog`.
/// - When `voices.zon` changes on disk, reloads automatically without restarting `tau daemon`.
/// - Entries with `.offered = false` are hidden from `GET /voices` and `ready`.
/// - When `voices.zon` is broken/unparseable, logs a warning and keeps the last good list in use.
pub const VoiceCatalog = struct {
    mu: std.Io.Mutex = .init,
    has_custom: bool = false,
    entries: []VoiceEntry = &.{},
    last_raw_hash: ?u64 = null,
    last_was_missing: bool = true,
    last_read_err: bool = false,

    /// Releases any cached custom voice entries.
    pub fn deinit(self: *VoiceCatalog, gpa: Allocator) void {
        freeVoiceEntries(gpa, self.entries);
        self.entries = &.{};
        self.has_custom = false;
        self.last_raw_hash = null;
        self.last_was_missing = true;
        self.last_read_err = false;
    }

    /// Reloads `<global_config_dir>/voices.zon` if changed and returns a newly allocated
    /// snapshot of offered `VoiceEntry` values owned by `out_gpa` (free with `freeVoiceEntries`).
    pub fn snapshotOffered(
        self: *VoiceCatalog,
        state_gpa: Allocator,
        out_gpa: Allocator,
        io: std.Io,
        global_config_dir: ?[]const u8,
    ) Allocator.Error![]VoiceEntry {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        try self.refreshLocked(state_gpa, io, global_config_dir);
        const src: []const VoiceEntry = if (self.has_custom) self.entries else &catalog;
        return cloneEntries(out_gpa, src);
    }

    fn refreshLocked(
        self: *VoiceCatalog,
        state_gpa: Allocator,
        io: std.Io,
        global_config_dir: ?[]const u8,
    ) Allocator.Error!void {
        const gdir = global_config_dir orelse {
            self.resetToBuiltinLocked(state_gpa);
            return;
        };
        if (gdir.len == 0) {
            self.resetToBuiltinLocked(state_gpa);
            return;
        }

        var arena = std.heap.ArenaAllocator.init(state_gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const path = try a.print("{s}/voices.zon", .{gdir});
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 * 1024)) catch |err| switch (err) {
            error.FileNotFound => {
                self.resetToBuiltinLocked(state_gpa);
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (!self.last_read_err) {
                    log.warn("failed reading {s}: {t}; keeping previous voice list", .{ path, err });
                }
                self.last_read_err = true;
                self.last_was_missing = false;
                self.last_raw_hash = null;
                return;
            },
        };

        const h = std.hash.Wyhash.hash(0, bytes);
        if (!self.last_was_missing and !self.last_read_err and self.last_raw_hash != null and self.last_raw_hash.? == h) {
            return;
        }
        self.last_was_missing = false;
        self.last_read_err = false;
        self.last_raw_hash = h;

        const z = try a.allocSentinel(u8, bytes.len, 0);
        @memcpy(z, bytes);
        var diag: std.zon.parse.Diagnostics = undefined;
        const parsed = std.zon.parse.fromSlice(VoicesZonFile, .{
            .gpa = a,
            .arena = a,
            .source = z,
            .diagnostics = &diag,
            .ignore_unknown_fields = true,
        }) catch |err| {
            log.warn("invalid ZON in {s}: {t}; keeping previous voice list", .{ path, err });
            return;
        };

        var offered_count: usize = 0;
        for (parsed.voices) |raw| {
            if (std.mem.trim(u8, raw.id, " \t\r\n").len == 0) {
                log.warn("invalid voice entry with empty id in {s}; keeping previous voice list", .{path});
                return;
            }
            if (raw.offered) offered_count += 1;
        }

        const next = try state_gpa.alloc(VoiceEntry, offered_count);
        var filled: usize = 0;
        errdefer {
            for (next[0..filled]) |e| {
                state_gpa.free(e.id);
                state_gpa.free(e.lang);
                state_gpa.free(e.label);
            }
            state_gpa.free(next);
        }

        for (parsed.voices) |raw| {
            if (!raw.offered) continue;
            const id_trimmed = std.mem.trim(u8, raw.id, " \t\r\n");
            const lbl_trimmed = std.mem.trim(u8, raw.label, " \t\r\n");
            const lang_trimmed = std.mem.trim(u8, raw.lang, " \t\r\n");
            const id_dup = try state_gpa.dupe(u8, id_trimmed);
            errdefer state_gpa.free(id_dup);
            const lang_dup = try state_gpa.dupe(u8, lang_trimmed);
            errdefer state_gpa.free(lang_dup);
            const label_dup = try state_gpa.dupe(u8, if (lbl_trimmed.len > 0) lbl_trimmed else id_trimmed);
            next[filled] = .{ .id = id_dup, .lang = lang_dup, .label = label_dup };
            filled += 1;
        }

        freeVoiceEntries(state_gpa, self.entries);
        self.entries = next;
        self.has_custom = true;
    }

    fn resetToBuiltinLocked(self: *VoiceCatalog, state_gpa: Allocator) void {
        if (self.has_custom) {
            freeVoiceEntries(state_gpa, self.entries);
            self.entries = &.{};
            self.has_custom = false;
        }
        self.last_raw_hash = null;
        self.last_was_missing = true;
        self.last_read_err = false;
    }
};

fn cloneEntries(gpa: Allocator, src: []const VoiceEntry) Allocator.Error![]VoiceEntry {
    if (src.len == 0) return &.{};
    const out = try gpa.alloc(VoiceEntry, src.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |e| {
            gpa.free(e.id);
            gpa.free(e.lang);
            gpa.free(e.label);
        }
        gpa.free(out);
    }
    for (src) |e| {
        const id_dup = try gpa.dupe(u8, e.id);
        errdefer gpa.free(id_dup);
        const lang_dup = try gpa.dupe(u8, e.lang);
        errdefer gpa.free(lang_dup);
        const label_dup = try gpa.dupe(u8, e.label);
        out[filled] = .{ .id = id_dup, .lang = lang_dup, .label = label_dup };
        filled += 1;
    }
    return out;
}

test "voice catalog contains canonical built-in voices with languages" {
    try std.testing.expectEqual(@as(usize, 6), catalog.len);
    const amy = findVoice("amy").?;
    try std.testing.expectEqualStrings("fr", amy.lang);
    try std.testing.expect(findVoice("GASPARD") != null);
    try std.testing.expectEqualStrings("Siwis", findVoice("siwis").?.label);
    try std.testing.expectEqualStrings("fr", findVoice("jessica").?.lang);
    try std.testing.expectEqualStrings("en", findVoice("albion").?.lang);
    try std.testing.expectEqualStrings("Albion", findVoice("albion").?.label);
    try std.testing.expect(findVoice("unknown") == null);
}

test "#126: VoiceCatalog handles absent, valid, not-offered, hot-reload, broken retention, and deletion" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cfg_dir);
    const zon_path = try gpa.print("{s}/voices.zon", .{cfg_dir});
    defer gpa.free(zon_path);

    var cat: VoiceCatalog = .{};
    defer cat.deinit(gpa);

    // 1. Absent file -> built-in catalog (6 voices including siwis, jessica, albion).
    {
        const list = try cat.snapshotOffered(gpa, gpa, io, cfg_dir);
        defer freeVoiceEntries(gpa, list);
        try std.testing.expectEqual(@as(usize, 6), list.len);
        try std.testing.expectEqualStrings("amy", list[0].id);
        try std.testing.expectEqualStrings("albion", list[5].id);
    }

    // 2. Valid voices.zon with an offered=false entry -> filters out not-offered voice.
    const valid_v1 =
        \\.{
        \\    .voices = .{
        \\        .{ .id = "amy", .label = "Amy", .lang = "fr", .offered = true },
        \\        .{ .id = "hidden", .label = "Hidden", .lang = "fr", .offered = false },
        \\        .{ .id = "albion", .label = "Albion", .lang = "en", .offered = true },
        \\    },
        \\}
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = zon_path, .data = valid_v1 });
    {
        const list = try cat.snapshotOffered(gpa, gpa, io, cfg_dir);
        defer freeVoiceEntries(gpa, list);
        try std.testing.expectEqual(@as(usize, 2), list.len);
        try std.testing.expectEqualStrings("amy", list[0].id);
        try std.testing.expectEqualStrings("albion", list[1].id);
        try std.testing.expectEqualStrings("en", list[1].lang);
    }

    // 3. Broken file while running -> last good list stays in use (does NOT drop to built-in).
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = zon_path, .data = ".{ .voices = { broken syntax" });
    {
        const list = try cat.snapshotOffered(gpa, gpa, io, cfg_dir);
        defer freeVoiceEntries(gpa, list);
        try std.testing.expectEqual(@as(usize, 2), list.len);
        try std.testing.expectEqualStrings("amy", list[0].id);
        try std.testing.expectEqualStrings("albion", list[1].id);
    }

    // 4. Changed while running to a new valid file -> reloads automatically.
    const valid_v2 =
        \\.{
        \\    .voices = .{
        \\        .{ .id = "synth_male", .label = "Synth", .lang = "fr", .offered = true },
        \\    },
        \\}
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = zon_path, .data = valid_v2 });
    {
        const list = try cat.snapshotOffered(gpa, gpa, io, cfg_dir);
        defer freeVoiceEntries(gpa, list);
        try std.testing.expectEqual(@as(usize, 1), list.len);
        try std.testing.expectEqualStrings("synth_male", list[0].id);
        try std.testing.expectEqualStrings("Synth", list[0].label);
    }

    // 5. File deleted -> returns to built-in catalog.
    try std.Io.Dir.cwd().deleteFile(io, zon_path);
    {
        const list = try cat.snapshotOffered(gpa, gpa, io, cfg_dir);
        defer freeVoiceEntries(gpa, list);
        try std.testing.expectEqual(@as(usize, 6), list.len);
    }
}
