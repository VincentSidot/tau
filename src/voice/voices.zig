//! Canonical built-in TTS voice catalog, default spoken persona, and reasoning
//! levels shared by `tau daemon` (`GET /voices`, `GET /sessions/:id/voice`) and
//! `tau-assistant` (`#76`, `#77`).

const std = @import("std");

/// Metadata for one available TTS voice returned by `GET /voices` and `ready` events.
pub const VoiceEntry = struct {
    id: []const u8,
    lang: []const u8,
    label: []const u8,
};

/// Canonical built-in TTS voices (single source of truth across daemon & clients).
pub const catalog = [_]VoiceEntry{
    .{ .id = "amy", .lang = "fr", .label = "Amy" },
    .{ .id = "gaspard", .lang = "fr", .label = "Gaspard" },
    .{ .id = "jm", .lang = "fr", .label = "JM" },
};

/// Built-in TTS voice names (ordered for cycling in `tau-assistant`).
pub const available_voices = [_][]const u8{ "amy", "gaspard", "jm" };

/// Default TTS voice identifier.
pub const default_voice: []const u8 = "amy";

/// Built-in reasoning effort cycle list.
pub const thinking_levels = [_][]const u8{ "off", "low", "high" };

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

/// JSON response payload for `GET /voices`.
pub const VoicesResponse = struct {
    voices: []const VoiceEntry = &catalog,
};

test "voice catalog contains canonical voices with language" {
    try std.testing.expectEqual(@as(usize, 3), catalog.len);
    const amy = findVoice("amy").?;
    try std.testing.expectEqualStrings("fr", amy.lang);
    try std.testing.expect(findVoice("GASPARD") != null);
    try std.testing.expect(findVoice("unknown") == null);
}
