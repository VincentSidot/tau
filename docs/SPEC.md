# `tau` (`τ`) — Spécification V0 (Simple-First)

> Un harness agentique minimal, pur Zig (`0.17.1`, zéro dépendance hors `std`, **binaire unique statique `tau`**), pensé *first* pour `neutrino`, découpé entre un **daemon headless (`tau daemon`)** et un **CLI fin scriptable (`tau`)**.

---

## 1. Principes non-négociables

1. **Simple-first, zéro framework.** Pas de TUI complexe, pas de SQLite, pas de runtime plugin (Lua/JS/WASM), pas de mémoire RAG intégrée (c'est le rôle de `kerr` via MCP en M4).
2. **Cœur découplé de l'interface.** Tout l'état (sessions, arbre de contexte, outils, hooks, coordination `neutrino`) vit dans `taud`. Le CLI `tau` est 100 % stateless : un script shell, `tmux`, un éditeur ou un futur TUI/Web UI parlent au même socket.
3. **Zéro invalidation KV par construction.** Le prompt système à la position `0` ne change **jamais** en cours de session. On bascule les modes/outils via `allowed_tools` / `tool_mode` (`neutrino #70`) et on injecte les skills/contextes en *append-only*.
4. **Budget de complexité strict.** 7 modules étanches, plafond indicatif de **~500 lignes par fichier**, et `core/` 100 % testable sans réseau ni GPU en `< 1 s` via un `MockLlmClient`.

---

## 2. Architecture & découpage (`~/dev/perso/zig/tau`)

```text
tau/
├── .zvm                     # 0.17.1
├── .githooks/pre-commit     # zig build lint + zig build test (bloquant)
├── build.zig                # produit : binaire unique statique `tau` (+ test / lint / fmt)
├── AGENTS.md                # conventions + garde-fous anti-monolithe
├── docs/
│   ├── SPEC.md              # cette spec (source de vérité)
│   └── STATE.md             # état courant et mesures
└── src/
    ├── protocol/            # Types JSON partagés tau <-> taud (0 logique métier)
    ├── store/               # Arbre de sessions JSONL append-only + tags/HEAD (pur I/O)
    ├── llm/                 # Client HTTP/SSE neutrino (+ fallback OpenAI) + MockLlm
    ├── tools/               # 4 core tools (read, edit, bash, fork/distill) + loader .zon + hooks
    ├── core/                # Boucle agent pure : (Store, Llm, Tools) -> Events
    ├── daemon/              # Serveur HTTP/SSE taud sur Unix socket (ou TCP) + signaux
    └── cli/                 # Client fin tau : parsing CLI + rendu texte ou --json
```

```mermaid
flowchart LR
    CLI["tau CLI / script / futur TUI"] -->|"HTTP+SSE (Unix sock ou TCP)"| DAEMON["taud (daemon/)"]
    DAEMON --> CORE["core/ (boucle agent pure)"]
    CORE --> STORE["store/ (sessions JSONL)"]
    CORE --> TOOLS["tools/ (4 core + .zon + hooks)"]
    CORE --> LLM["llm/ (client neutrino)"]
    LLM -->|"chat, /v1/sessions, /v1/cache, /v1/vram"| NEUTRINO["neutrino-serve"]
    TOOLS -.->|"M4: stdio"| KERR["kerr MCP"]
```

---

## 3. Les 4 contrats stables

### Contrat 1 — Session sur disque : arbre JSONL append-only

Stockage par défaut : `~/.local/share/tau/sessions/<session_id>.jsonl` (un fichier lisible au `cat`/`jq`, une ligne = un nœud immuable).

```json
{"id":"n0","parent":null,"ts":1765620000,"kind":"meta","data":{"cwd":"/repo","model":"qwen4-35b-a3b","system_hash":"a1b2c3","neutrino_ns":"tau-s1"}}
{"id":"n1","parent":"n0","ts":1765620001,"kind":"system","data":{"content":"...","tools":[...]}}
{"id":"n2","parent":"n1","ts":1765620005,"kind":"user","data":{"content":"Inspecte build.zig","images":[]}}
{"id":"n3","parent":"n2","ts":1765620007,"kind":"assistant","data":{"reasoning":"...","content":null,"tool_calls":[...]}}
{"id":"n4","parent":"n3","ts":1765620007,"kind":"tool","data":{"call_id":"call_1","name":"read","output":"...","exit_code":0}}
{"id":"n5","parent":"n4","ts":1765620009,"kind":"assistant","data":{"content":"build.zig définit..."}}
{"id":"n6","parent":"n1","ts":1765620050,"kind":"compact","data":{"summary":"...","replaces_ns":"tau-s1"}}
```

Un petit fichier compagnon `<session_id>.refs.json` (écriture atomique `tmp + rename`) garde uniquement les pointeurs mutables :
```json
{
  "head": "n5",
  "pinned": "n1",
  "branches": { "main": "n5", "explore-1": "n4b" },
  "neutrino_sessions": { "main": 12, "explore-1": 13 }
}
```
- **Rollback (`tau rollback n2`)** = déplacer `head` sur `n2` (0 perte d'historique).
- **Branche (`tau fork`)** = créer un pointeur de branche + appeler `POST /v1/sessions/:id/fork` (`~0.36 ms` CoW).

---

### Contrat 2 — Protocole `tau <-> taud` (HTTP/1.1 + SSE)

Par défaut sur Unix domain socket (`$XDG_RUNTIME_DIR/tau/taud.sock`, perms `0600`). Option `--listen 127.0.0.1:7420` pour déploiement distant/VM sans changer une ligne du protocole.

| Méthode & Route | Rôle |
|---|---|
| `GET /health` | État de `taud`, lien `neutrino-serve`, sessions actives, VRAM |
| `POST /sessions` | Crée une session (`cwd`, `system?`, `profile?`, `neutrino_session?`) |
| `GET /sessions` | Liste les sessions et leurs branches |
| `GET /sessions/:id` | Métadonnées, `head`, arbre des nœuds |
| `DELETE /sessions/:id` | Supprime une session (+ purge `DELETE /v1/cache/namespace/:ns`) |
| `POST /sessions/:id/turns` | Envoie un message utilisateur (`content`, `images?`, `branch?`, `tool_mode?`, `allowed_tools?`, `reasoning_effort?`) → **stream SSE** (`reasoning`, `delta`, `tool_start`, `tool_end`, `turn_done`, `error`) |
| `POST /sessions/:id/cancel` | Annule le tour en cours (propage l'annulation à `neutrino-serve` + kill process `bash`) |
| `POST /sessions/:id/fork` | Forke la branche courante (`name?`) → CoW `neutrino /v1/sessions/:sid/fork` |
| `POST /sessions/:id/distill` | Exécute un prompt sur une branche éphémère, renvoie le résumé sur la branche parente et détruit la branche enfant |
| `POST /sessions/:id/rollback` | Déplace `head` sur un `node_id` antérieur |
| `POST /sessions/:id/compact` | Compact chirurgical : résume, repart du nœud `pinned` (`n1`), purge l'ancien namespace |
| `GET /tools` | Liste les outils actifs (core + `.zon` + MCP) |
| `GET /search` | Recherche cross-sessions (`q`, `project?`, `kind?` ∈ `user\|assistant\|tool\|title`, `regex?`, `limit?`, `cursor?`) — `match_ranges` (`start`, `end`) sont des offsets en octets UTF-8 dans `snippet` |

---

### Contrat 3 — Ergonomie CLI `tau` (scriptable, composable)

Chaque commande supporte `--json` (sortie JSON / NDJSON stricte pour scripts et pipes) et `--socket <path>` / `--host <url>` (`TAU_HOST`).

```sh
# Démarrer le daemon (en foreground ou service systemd --user)
tau daemon --neutrino http://127.0.0.1:8081

# Créer une session et envoyer un tour (stdin pipable !)
SID=$(tau new --cwd . --quiet)
tau send -s "$SID" "Explique la structure de src/serve/"
git diff | tau send -s "$SID" --tool-mode none "Fais une revue rapide de ce diff"

# Mode lecture seule sans invalider le cache KV (0 ms re-prefill!)
tau send -s "$SID" --allowed-tools read "Propose un plan de refacto"

# Pattern Read-Distill-Drop (explore dans un fork jetable, injecte la synthèse dans main)
tau distill -s "$SID" "Lis tous les logs d'erreur dans zig-out/ et extrais uniquement la root cause"

# Arbre, rollback, compact chirurgical
tau tree -s "$SID"
tau rollback -s "$SID" n3
tau compact -s "$SID"

# Attacher/suivre une session en cours depuis un autre terminal
tau watch -s "$SID"
```

Codes de sortie Unix propres : `0` OK, `1` erreur runtime/LLM, `2` erreur d'arguments, `130` annulé (`SIGINT` déclenche `POST /cancel`).

---

### Contrat 4 — Core minimal & customisation sans recompilation

#### Les 4 primitives core (toujours présentes, écrites en Zig pur)
1. **`read`** : lecture de fichier bornée (`path`, `offset?`, `limit?`), numérotation de lignes, détection binaire.
2. **`edit`** : remplacement exact (`path`, `old_text`, `new_text`, erreur si ambigu ou absent) ou création de fichier.
3. **`bash`** : exécution commande shell (`cmd`, `cwd?`, `timeout_ms?`), capture `stdout`/`stderr` plafonnée (ex. 32 KiB avec sauvegarde du flux complet dans `/tmp/tau-out/...` si tronqué).
4. **`fork_distill`** (exposé au modèle en M2) : permet au modèle lui-même de déléguer une sous-tâche bruyante (grep massif, lecture d'image/log) dans une branche CoW jetable et de ne récupérer que la synthèse propre.

#### Outils custom (`.tau/tools/*.zon` et `~/.config/tau/tools/*.zon`)
Un fichier `.zon` + n'importe quel exécutable/script (Zig, Python, Bash, binaire) :

```zig
.{
    .name = "blender_render",
    .description = "Render the active Blender scene and return the output PNG path.",
    .exec = .{ "python3", ".tau/scripts/blender_render.py" },
    .timeout_ms = 60_000,
    .gpu_vram_mib = 4096, // taud baisse automatiquement neutrino via /v1/vram/budget !
    .parameters =
    \\{"type":"object","properties":{"samples":{"type":"integer"}},"required":[]}
    ,
}
```
- **Contrat d'exécution** : `taud` écrit les arguments JSON sur `stdin`, passe `TAU_SESSION_ID` / `TAU_CWD` en env, lit `stdout` (tronqué proprement si géant). Code retour `!= 0` → renvoyé au modèle comme erreur outil structurée.

#### Hooks légers (`.tau/hooks.zon` ou `~/.config/tau/hooks.zon`)
```zig
.{
    .pre_tool = .{ ".tau/hooks/check_bash.sh" },   // exit 0=allow, exit 2=deny (stdout=raison renvoyée au modèle)
    .post_tool = .{},
    .on_compact = .{},
}
```

#### Outils côté frontend (`client_tools` — HTTP/1.1 + SSE, zéro WebSocket)
Permet à un frontend distant ou spécialisé (Web UI, app desktop, émulateur de jeu, frontend vocal) d'exposer ses propres outils au modèle sans toucher au daemon ni casser le KV cache :

1. **Déclaration à la création de session (`POST /sessions`)** :
   - Champ optionnel `client_tools: [{ name, description, parameters, timeout_ms? }]` persisté dans `<id>.refs.json` (schémas immuables en position 0 → **100 % KV prefix hit**).
   - `timeout_ms` : optionnel, défaut `30000` ms ; `0` = sans timeout (attend réponse, `POST /cancel`, ou fermeture du SSE).
   - **Collisions rejetées (`400 Bad Request`)** : un `client_tool` ne peut pas écraser un builtin d'orchestration intouchable (`fork_distill`, `delegate_async`, `task_status`, `cancel_task`), ni un outil host/MCP actif de la session, ni dupliquer un nom dans `client_tools`.
   - **Sous-agents (`delegate_async`)** : n'héritent pas des `client_tools` (tâches de fond indépendantes du frontend).
2. **Exécution via SSE + `POST /sessions/:id/tool_result`** :
   - Quand le modèle émet un ou plusieurs `client_tools` dans un step, le daemon émet tous les événements SSE `tool_call_request` (`call_id`, `name`, `arguments`, `timeout_ms`) du batch d'un coup (parallélisable côté frontend) puis attend sur une `Condition` avec heartbeat SSE (`: ping\n\n` + détection `POLLHUP`) toutes les 2 s.
   - Le frontend renvoie chaque résultat sur `POST /sessions/:id/tool_result` avec `{ call_id, output, images?, exit_code? }` (`200` OK, `404` inconnu/expiré, `409` déjà résolu).
   - **Multimodal natif** : `images` (data URI base64 PNG/JPEG) est persisté dans `SessionNode.images` et sérialisé en `image_url` sur le message `role: "tool"` vers `neutrino-serve`.
   - **Résilience** : timeout → `exit_code: 124`, annulation ou coupure SSE → `exit_code: 130` (toujours persisté en nœud `.tool` pour préserver la validité de l'arbre JSONL).

---

## 4. Super-pouvoirs `neutrino` câblés nativement

| Capacité `tau` | Endpoint `neutrino-serve` utilisé | Gain concret |
|---|---|---|
| Mode `/plan`, read-only, restriction dynamique | `allowed_tools` + `tool_mode` (`#70`) | **0 token invalidé**, TTFT `~50 ms` même à 200k ctx |
| `tau fork` & `tau distill` (texte ou screenshots) | `/v1/sessions` + `/fork` + `/merge` (`#28`, `#70`) | Fork **`< 1 ms`** CoW, contexte parent propre |
| `tau compact` chirurgical | `cache_policy: "pin"` + `DELETE /v1/cache/namespace/:ns` (`#68`, `#69`) | Rewind instantané sur `layer0` + libération RAM & NVMe L3 |
| Reprise après redémarrage serveur | L3 Disk Cold Store (`#68`) via `cache_namespace` stable | Rechargement `16×` plus rapide qu'un re-prefill |
| Outils GPU coexistants (ex. Blender) | `POST /v1/vram/budget` (`#22`, `#29`) | Libère la VRAM demandée en `~50 ms`, restaure juste après |

*Fallback propre* : si `tau` pointe vers un serveur OpenAI standard (sans extensions `neutrino`), `llm/` détecte les capacités via `GET /health` au démarrage et dégrade gracieusement (mode stateless OpenAI classique).

---

## 5. Feuille de route par jalons (incrémental et testable)

| Jalon | Livrable | Critère de sortie (« Done ») |
|---|---|---|
| **M0 — Squelette** | Repo `~/dev/perso/zig/tau`, `build.zig` (binaire unique statique `tau`), `.zvm`, `zlinter`, pre-commit, `protocol/`, `tau daemon` + `tau health` sur Unix socket | `zig build test` + `tau health` retourne JSON sur socket Unix |
| **M1 — Boucle agent V0** | `store/` (JSONL + refs), `llm/` (SSE `neutrino` + `MockLlm`), `tools/` (`read`, `edit`, `bash`), `core/` (boucle multi-tours + cancel), `tau new/send/ls/tree/rollback` | Unit tests `core/` complets sur `MockLlm` + session réelle fonctionnelle sur `neutrino-serve` |
| **M2 — Arbre & zéro-invalidation** | `allowed_tools` / `tool_mode` dans `tau send`, `tau fork` / `tau distill` (texte + `--image`) branchés sur `/v1/sessions` | Test end-to-end sur `neutrino-serve` prouvant 100 % KV prefix hit sur switch d'outils + `distill` propre |
| **M3 — Extensibilité & Ops** | Compact chirurgical (`/v1/cache/*`), loader `.tau/tools/*.zon`, `gpu_vram_mib` VRAM handoff (`/v1/vram/budget`), hooks `pre_tool`/`post_tool` | Tests unitaires + test live VRAM shrink/grow + purge cache confirmée |
| **M4 — Bridge MCP (`kerr`)** | Module isolé `src/mcp/` (client MCP stdio minimal : `tools/list`, `tools/call`, injection instructions `essential` dans le tour initial) | `tau` interroge directement une KB `kerr` via MCP |

---

## 6. Décisions actées (validées)

1. **Packaging** : **binaire unique statique `tau`** (`tau daemon` pour le serveur headless, autres sous-commandes pour le client CLI). Build statique pur Zig (`musl` / sans dépendance dynamique) pour déploiement 1-fichier en local ou sur VM distante.
2. **Chemin du repo** : `~/dev/perso/zig/tau` (reparti au propre).
3. **Pas d'auto-start** : si le socket n'est pas actif, `tau` échoue clairement avec un message explicite (`daemon not running — start with: tau daemon`).
4. **Config** : `~/.config/tau/` (global utilisateur) fusionné avec `.tau/` (projet), où le projet complète/surcharge le global.
