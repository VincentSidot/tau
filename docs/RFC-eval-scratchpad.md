# RFC — Data-Oriented Lisp Runtime (`eval`), `/void/` RAM VFS, Multi-Agent Control & Multimodal-First

> **Statut** : `ACCEPTED / v7` — Architecture validée et alignée avec le retour moteur `neutrino` (`#112`, `#113`, `#131`, `#141`, `#142`), prête pour ouverture des tickets dans `.tickets/`.
> **RFC sœur** : [RFC-shell-sandbox.md](RFC-shell-sandbox.md) (Sandbox Shell Kernel-First, `/void/self/permissions`, Juge IA `neutrino`, Mode AFK & Approvals TUI).
> **Portée** : `src/lisp/` (nouveau), `src/voidfs/` (nouveau ou `src/tools/voidfs.zig`), `src/tools/`, `src/core/`, `src/daemon/`, `src/mcp/`.

---

## 1. Motivation & Objectifs

Avec `neutrino`, deux capacités structurantes existent déjà au niveau moteur :
1. **Load/unload de tools sans invalidation KV** (`allowed_tools` / `tool_mode`),
2. **Zero-fork-cost KV prefix sharing** (forker un agent sur le même préfixe ne recalcule pas le prefill, tant que position `0` et `reasoning_effort` restent constants), plus des primitives multimodales natives (`/v1/images/*`, `/v1/vision/score`).

Le vrai levier côté `tau` est donc de donner au modèle un **plan de contrôle programmable, sandboxé et multimodal-first** qui évite :
- de faire transiter des payloads MCP/FS bruts de 40 KiB dans l'historique LLM,
- de payer N tours LLM séquentiels pour orchestrer des sous-agents, des filtres ou des scores d'images,
- de casser le principe pure Zig / zéro dépendance en embarquant une VM JS/Lua/WASM.

### Cahier des charges visé
1. **Dialecte connu des LLMs** : sous-ensemble **Clojure / EDN pur**, très présent dans le pretraining (y compris `nemochonk`/`qwen`/`mistral`).
2. **Faible coût syntaxique & haute expressivité** : peu de tokens, immuabilité par défaut, type-safety pragmatique sur données dynamiques.
3. **Sandbox complète & persistance inter-tours** : exécution 100 % isolée en mémoire ; les gros payloads survivent entre les tours (`ValueStore` + auto-spill `*1..*3`).
4. **VFS RAM `/void/` (style `/proc` + Plan 9)** : remplace un simple `/scratchpad` par un namespace unifié par agent et par groupe (`/void/self/`, `/void/agents/<id>/`, `/void/groups/<gid>/`), monté directement sur `read` / `edit` et accessible depuis `eval`.
5. **Action-ready & Agent-control** : appels MCP, tools host (`read`, `edit`, `bash`), et pilotage complet d'agents zero-fork-cost (`spawn`, `fork`, `status`, `send`, `broadcast`, `await`, `cancel`) sous les mêmes garde-fous.
6. **Multimodal-first** : les images sont des valeurs natives de première classe (`ImageRef` zero-copy), manipulables, scorables (`/v1/vision/score`), partageables entre agents via `/void/.../media/`, et affichables explicitement au VLM via `(img/view ...)`.
7. **Maîtrise stricte du temps & cut à la volée** : budgets orthogonaux (steps, temps, mémoire, appels, agents) + préemption `< 10 µs` sur `cancel_flag` (`Ctrl+C`) avec annulation en cascade.

---

## 2. Positionnement vis-à-vis des principes de `tau`

`AGENTS.md` stipule *"No embedded scripting VM"*. Cette RFC propose une **dérogation strictement bornée et assumée** :

- **Ce que c'est** : un **évaluateur pure-data Clojure-EDN** en Zig pur (~800–1100 L réparties en petits fichiers `< 400 L`), sans bytecode VM, sans GC (arena borné par évaluation), sans I/O direct hors bridges contrôlés.
- **Ce que ce n'est PAS** : un langage de plugins généraliste (les custom tools restent des exécutables `.zon` et des serveurs MCP).
- **Zéro invalidation KV** : schéma de tool `eval` fixe ; la découverte MCP, les bindings persistants, les fichiers `/void/` et les agents vivants ne mutent **jamais** le prompt système en position `0`.

---

## 3. Architecture d'ensemble

```text
LLM Turn (main agent ou sub-agent <agent_id>)
  │
  ├── read / edit ───────────► path "/void/*" ? ──► VoidFS (RAM VFS + fichiers /proc synthétiques)
  │                            sinon ─────────────► Host FS (comportement existant)
  │
  ├── mcp_<srv>_<tool> ──────► (mode direct) ─────► Daemon McpPool
  │
  └── eval { code | file, budget }
         │
         ▼
    src/lisp/ Evaluator (pure Zig, step-bounded, BoundedArena, cancel_flag)
         │
         ├── Data primitives (Clojure-EDN pures, immuables)
         ├── (def x ...) / *1..*3 ──► AgentWorkspace.bindings (ValueStore LRU)
         ├── (load "/void/...") ────► VoidFS (/void/self/scratch/*, /void/groups/<gid>/shared/*)
         ├── (img/...) ─────────────► MediaStore (/void/.../media/) + neutrino /v1/vision/score & /v1/images/*
         ├── (agent/...) ───────────► TaskManager + zero-fork-cost explore + VoidFS inbox/groups
         ├── (mcp/...) ─────────────► ToolGate (allowed_tools + hooks + inputSchema) ─► Daemon McpPool
         └── (tool/call ...) ───────► ToolGate (allowed_tools + hooks) ───────────────► core/tools Registry
```

---

## 4. `/void/` — Le VFS RAM & `/proc` Multi-Agents

Plutôt qu'un `/scratchpad` isolé, tout agent (le main agent et chaque sub-agent) voit un espace de noms RAM **`/void/`** résolu relativement à son propre `agent_id` par le daemon. Il est accessible directement via `read` et `edit` (zéro nouveau tool FS) ainsi que depuis `eval`.

```text
/void/
├── manual/                         # [RO statique compilé, 0 RAM] Documentation progressive à la demande
│   ├── index                       # Carte courte des topics (~15 lignes)
│   ├── lisp                        # Dialecte Clojure-EDN, (shape x), (def ...), *1..*3
│   ├── void                        # Règles /void/, alias (scratch/, @id/, #gid/), void/*
│   ├── mcp                         # mcp/servers, mcp/tools, mcp/schema, mcp/call, mcp/batch
│   ├── agents                      # agent/fork, spawn, group, board, await, cancel
│   ├── img                         # ImageRef, img/load, img/score, img/generate, img/view
│   └── history                     # Compaction-awareness & recherche dans l'historique pré-compaction
│
├── scripts/                        # [RO] Playbooks promus du projet (.tau/scripts/*.clj + global)
│   └── audit_leaks.clj             # Chargeable via (load "/void/scripts/audit_leaks.clj")
│
├── self/                           # Espace privé de l'agent courant (R/W sur scratch/ & media/)
│   ├── scratch/                    # Scripts Clojure, notes, brouillons (R/W)
│   │   └── analyze.clj
│   ├── media/                      # Images capturées / générées / reçues (R/W via img/*)
│   │   └── img_01.png
│   ├── status                      # [RO synthétique] id, role, branch, ctx_pct, compactions, slots_free, vram_free_mib, budget, step
│   ├── permissions                 # [RO synthétique] profil sandbox, fs.rw/ro/deny, net, guard, afk, grants (cf. RFC-shell-sandbox.md)
│   ├── env                         # [RO synthétique] bindings Lisp actifs + shapes + tailles RAM
│   ├── inbox                       # [RO synthétique] messages reçus (parent, pairs, humain)
│   ├── compaction                  # [RO synthétique] état compaction (seuil, segments compactés, head)
│   └── history/                    # [RO synthétique, streamé depuis src/store/ JSONL — 0 RAM dupliquée]
│       ├── index                   # Table compacte des nœuds de la branche ([n12 user 84B "..."])
│       ├── turns/<node_id>         # Contenu complet d'un nœud (même pré-compaction !)
│       └── compactions/<id>        # Résumé + plage de nœuds couverts par chaque compaction
│
├── agents/                         # [RO synthétique] index de tous les agents de la session
│   └── <agent_id>/                 # Vue sur un autre agent (RO + écriture uniquement sur inbox)
│       ├── status                  # [RO] phase (IDLE/PREFILL/THINKING/GEN/TOOL/DONE), step, live_tail
│       ├── scratch/                # [RO] lecture des scripts/sorties de cet agent
│       ├── media/                  # [RO] lecture zero-copy des images produites par cet agent
│       ├── result                  # [RO] synthèse finale (si terminé)
│       └── inbox                   # [WO append-only] écrire ici = message / steering vers <agent_id>
│
└── groups/                         # Workspaces partagés créés pour un groupe d'agents
    └── <group_id>/                 # ex. /void/groups/refactor-kv/
        ├── manifest                # [RO] owner, membres, statut, deadline/budget du groupe
        ├── board                   # [R/W append-only] fil de discussion inter-agents horodaté
        ├── shared/                 # [R/W] fichiers/artefacts partagés (edit avec CAS atomique)
        └── media/                  # [R/W] galerie d'images partagée zero-copy
```

### Règles d'accès & sémantique `read` / `edit`
| Chemin | `read` | `edit` |
| --- | --- | --- |
| `/void/self/scratch/*` | Lecture par tranche de lignes (listing sur le dossier) | Création (`old_text: ""`), patch exact, suppression |
| `/void/self/status`, `env`, `inbox` | Généré à la volée (0 octet dupliqué, style `/proc`) | Refusé (`ReadOnly`) |
| `/void/agents/` | Liste des agents actifs/récents + phase + `elapsed_ms` | Refusé (`ReadOnly`) |
| `/void/agents/<id>/status`, `scratch/*`, `result` | Lecture seule (permet d'inspecter sans perturber) | Refusé (`ReadOnly`) |
| `/void/agents/<id>/inbox` | Refusé (privé à `<id>`) ou limité au parent | `old_text: ""` = **append** un message vers `<id>` (unifie `message_task`) |
| `/void/groups/<gid>/board` | Lecture du fil inter-agents (`[ts][from] message`) | `old_text: ""` = **append** un post signé avec `from=<self>` |
| `/void/groups/<gid>/shared/*` | Lecture (uniquement membres du groupe + parent) | Création / patch atomique protégé par mutex (CAS sur `old_text`) |

### Garde-fous RAM & Sécurité
- **Identité non falsifiable** : `self` et le champ `from` sur `inbox`/`board` sont injectés par le daemon depuis le contexte d'exécution courant.
- **Anti-traversal** : rejet de `..`, octets nuls, chemins `> 128` octets.
- **Quotas hiérarchiques par session** (tous configurables) :
  - `/void/self/scratch/`: `4 MiB` / `64` fichiers / `512 KiB` max par fichier.
  - `/void/groups/<gid>/shared/` + `board`: `8 MiB` / `64` fichiers.
  - `/void/**/media/`: `32 MiB` max par session (éviction LRU sur images non référencées).
  - Plafond global RAM `/void/` par session : `48 MiB` (libéré intégralement à la fermeture/éviction de session).
- **Isolation `bash`** : `/void/` vit uniquement en RAM dans le daemon -> invisible au FS disque, zéro pollution `git status`, portable Linux + macOS.
- **Clonage Copy-on-Write au fork** : lors d'un fork (`agent/fork`, `agent/spawn :fork true`, ou `/fork` humain), `ValueStore` (valeurs immuables) et `MediaStore` (blobs refcountés) sont clonés en **CoW (~0 octet copié)**. Les mutations d'un sous-agent n'affectent jamais le parent et disparaissent proprement s'il échoue ou est annulé ; s'il réussit, ses résultats restent lisibles dans `/void/agents/<id>/`.
- **Promotion de playbooks (`/void/scripts/`)** : un script affiné dans `/void/self/scratch/*.clj` peut être promu par l'utilisateur (`/void promote scratch/audit.clj`) vers `.tau/scripts/audit.clj` (versionné git), monté en **RO** dans `/void/scripts/` sur toutes les futures sessions et chargeable via `(load "/void/scripts/audit.clj")`.

### Tooling ergonomique `/void/` (zéro friction pour le modèle)
Pour éviter que le modèle perde des tokens à naviguer ou à faire du boilerplate `edit {old_text: ""}`, `/void/` expose une **boîte à outils compacte** aussi bien côté `read` que côté `eval` (`void/*`) :

1. **Vue racine synthétique (`read "/void"`)** :
   - Un seul `read` sur `"/void"` retourne un résumé compact : fichiers `self/scratch`, médias, agents vivants (id + phase), groupes actifs et quotas RAM. Zéro besoin de faire 4 listings séparés.
2. **Primitives `void/*` dans `eval` (8 fonctions max, typées)** :

| Primitive | Rôle |
| --- | --- |
| `(void/tree)` | Snapshot structuré complet (self, agents, groupes, quotas) en 1 appel. |
| `(void/ls path)` | Liste structurée `[{:path :bytes :lines :kind}]` (sans parser du texte). |
| `(void/read path)` | Lit un fichier `/void/*` (auto-parse EDN/JSON si `.edn`/`.json` ou `:parse true`). |
| `(void/write path val)` | Écrit texte ou sérialise directement une valeur EDN/JSON (zéro boilerplate). |
| `(void/append path line)` | Append atomique (notes, `inbox`, `board` — signé `from=<self>`). |
| `(void/patch path old new)` | Remplacement exact unique in-place (identique à `edit`, composable en boucle). |
| `(void/update path (fn [cur] ...))` | **Read-Modify-Write atomique** sous lock : plusieurs agents peuvent enrichir un même fichier EDN de groupe (ex. `findings.edn`) sans jamais s'écraser. |
| `(void/rm path)` / `(void/grep pat path)` | Suppression immédiate (libère quota) + recherche en RAM (compense le fait que `bash`/`rg` ne voit pas `/void/`). |

3. **Alias de chemins courts dans `void/*`** (en plus des chemins absolus `/void/...`) :
   - `"scratch/a.clj"` -> `"/void/self/scratch/a.clj"`
   - `"@a1/status"` -> `"/void/agents/a1/status"`
   - `"#g1/board"` / `"#g1/shared/findings.edn"` -> `"/void/groups/g1/..."`
4. **Auto-découverte sans bloat de prompt** :
   - `(help)` / `(help :void)` / `(help :agent)` / `(help :img)` retourne en 10 lignes la cheatsheet à la demande.
   - Toute erreur `/void/` (`ReadOnly`, `NotFound`, `QuotaExceeded`) inclut un indice actionnable (chemins accessibles ou plus gros fichiers à libérer).
5. **Visibilité côté humain (`tau chat`)** :
   - Commande `/void` (ou vue dans l'inspecteur `Alt+A`) pour inspecter les fichiers en RAM, lire le `board` d'un groupe en direct et surveiller l'empreinte mémoire.

### Compaction-Awareness & Accès à l'historique (`/void/self/history`)
`tau` persiste déjà toute la branche de session en JSONL append-only dans [src/store/](../src/store/). L'exposer en **RO synthétique** dans `/void/self/` règle le problème classique de la perte d'information après compaction — **sans dupliquer un seul octet en RAM** :

- **Conscience de la compaction (`/void/self/status` & `/void/self/compaction`)** :
  - Indique l'occupation contexte (`ctx: 142k/262k (54%)`), le nombre de compactions déjà effectuées, le seuil d'auto-compaction et les plages de nœuds compactés (`seg-1: n1..n24 -> summary n25`).
  - Permet au modèle de sauver proactivement ses invariants importants dans `/void/self/scratch/` ou `(def ...)` avant compaction, et de savoir explicitement qu'une partie du passé a été résumée.
- **Recherche & lecture pré-compaction (streaming sur `src/store/`)** :
  - Via `read "/void/self/history/index"` ou `read "/void/self/history/turns/n14"`.
  - Via `eval` :
    - `(history/search "kv_cache" {:roles [:user :assistant :tool] :limit 10 :mode :lexical})` (ou `(void/grep "kv_cache" "/void/self/history")`) -> scanne le JSONL en streaming et renvoie `[{:id "n14" :role "tool" :tool "read" :snippet "..." :bytes 4200 :score 1.0}]`.
    - `(history/get "n14")` -> récupère le contenu exact du tour pré-compaction pour le filtrer/shaper avant de le réinjecter dans le contexte courant.
- **Évolution RAG natif `neutrino` (prévu dans le contrat dès V1)** :
  - L'option `:mode` de `history/search` (et d'un futur `void/search`) prévoit dès le départ `:lexical` | `:semantic` | `:hybrid` + `:top-k`.
  - En V1, seul `:lexical` est actif (zéro dépendance). Dès que `neutrino` exposera ses primitives RAG optimisées (embeddings / rerank / vector search), `tau` les détectera automatiquement et activera `:semantic` / `:hybrid` sur l'historique de session (et les `board`/`shared` de groupes) **sans changer l'API côté modèle**, avec fallback gracieux sur `:lexical` sinon.
- **Indice minimal post-compaction** : le nœud de résumé généré par la compaction porte 1 ligne standard :
  `[compacted n1..n24 — exact past messages remain searchable via /void/self/history or (history/search "...")]`.

---

## 4bis. Progressive Disclosure — Enseigner le système sans gonfler le contexte

Pour que le modèle utilise efficacement `/void/`, `eval`, `agent/*`, `img/*` et `history/*` **sans jamais charger un manuel de 2 000 tokens en position `0`** :

### Couche 0 — Prompt système minimal (~90–120 tokens, immutable)
Le system prompt (position `0`) ne contient qu'une **carte d'entrée de 4 lignes** + le schéma concis du tool `eval` :
> - RAM workspace `/void/` (via `read`/`edit`): `/void/self/` (scratch, media, status, history), `/void/agents/<id>/`, `/void/groups/<gid>/`.
> - Runtime Clojure-EDN `eval`: data-shaping, persistent `(def ...)`, MCP/tool/agent/image orchestration under budget.
> - Self-discovery: `read "/void"` for live state, `read "/void/manual"` or `(help :topic)` (`:lisp :void :mcp :agents :img :history`) only when needed.

Sur un tour simple ("explique cette fonction"), **0 token de doc supplémentaire n'est payé**.

### Couche 1 — Manuel synthétique à la demande (`/void/manual/*` & `(help :topic)`)
- Compilé en constantes statiques dans le binaire `tau` (**0 octet de RAM dynamique**).
- Chaque page fait **15–25 lignes max** : table des primitives + **1 seul exemple idiomatique** (ce qui suffit à ancrer un LLM sur du Clojure standard).
- Chargé en *append-only* uniquement quand la tâche en a besoin -> **zéro invalidation KV**.

### Couche 2 — Affordances & erreurs auto-guidantes (Just-In-Time)
- `read "/void"` et `(void/tree)` affichent une ligne de pistes contextuelles (`manuals: /void/manual/{lisp,void,mcp,agents,img,history}`).
- **Auto-spill (`*1`)** inclut directement un micro-hint d'usage (`Next: (->> *1 (take 5))`).
- **Messages d'erreur guidés** :
  - Fonction inconnue -> suggestion du nom proche + `see (help :agent)`.
  - Chemin RO ou inexistant -> liste des chemins accessibles.
  - Quota plein -> top 3 fichiers/bindings les plus gros à nettoyer via `(void/rm ...)` / `(undef ...)`.
- **Compaction** -> 1 ligne rappelant `/void/self/history`.

---

## 5. Orchestration & Discussion Inter-Agents (Zero-Fork-Cost `neutrino`)

### Pourquoi `neutrino` + `eval` change la donne
Dans `neutrino`, forker un sous-agent à partir du préfixe KV courant est quasi gratuit (**zero-fork-cost** : `364 µs` sur Qwen4, `1.5 µs` sur NemoChonk, aucun prefill recalculé si position `0` et `reasoning_effort` restent invariants — cf. [src/core/explore.zig](../src/core/explore.zig)).

Pour exploiter **explicitement** le moteur `neutrino` (au-delà du prefix-matching implicite) :
- **Fork CoW explicite** : `POST /v1/sessions/:id/fork` (garantit le partage KV exact y compris multimodal) et `POST /v1/sessions/merge` si l'on réintègre une branche.
- **Hygiène KV Cache** :
  - `cache_policy: "ephemeral"` par défaut sur les workers `agent/pmap` jetables (évite d'évincer le KV RAM/NVMe du parent dans `SessionStore`/`DiskCache`).
  - `cache_namespace: "grp:<gid>"` sur `(agent/group ...)` + **`DELETE /v1/cache/namespace/grp:<gid>`** automatique à la fermeture du groupe pour libérer immédiatement la RAM/NVMe côté `neutrino`.
- **Concurrence réelle pilotée par `GET /v1/capabilities`** : `agent/pmap` plafonne automatiquement `:concurrency` à `min(requested, capabilities.max_slots)` (et `slots_free` via `/v1/metrics`). Sur **Qwen4** (`max_slots = 8`), fan-out parallèle réel ; sur **NemoChonk** (`max_slots = 1` aujourd'hui), exécution séquentielle zero-fork-cost (`1.5 µs`/switch) sans risque que les workers en file d'attente n'expirent sur `:timeout-ms` avant d'avoir démarré !
- **Contrôles de coût & confiance `neutrino` natifs** (options acceptées sur `agent/fork`, `agent/spawn`, `agent/pmap`) :
  - `:thinking-budget N` -> `thinking_budget_tokens` (force `[/THINK]` proprement),
  - `:latent-steps N` (+ `:latent-temp T`) -> **LaTER** (validé sur Qwen4 & NemoChonk),
  - `:include-entropy true` -> expose `:first-step-entropy` / `:mean-entropy` dans le résultat pour permettre au script Lisp de détecter l'incertitude et relancer/escalader,
  - `:schema {...}` -> transmis via `response_format: { type: "json_schema", ... }` dès que supporté par `neutrino` (masquage sampler zéro-invalidation KV), avec validation locale `tau` en fallback.

Au lieu de faire 6 allers-retours LLM pour lancer 3 agents, poller `task_status`, envoyer un message et agréger, le modèle **programme directement la coordination** dans `eval` :

```clojure
;; Fan-out zero-fork-cost sur un groupe partagé + steering conditionnel + synthèse
(let [grp (agent/group "audit-kv" {:timeout-ms 30000})
      a1  (agent/spawn {:goal "Inspecte src/core/explore.zig" :group grp :fork true :allowed ["read"]})
      a2  (agent/spawn {:goal "Inspecte src/llm/root.zig"     :group grp :fork true :allowed ["read"]})
      ;; Attente bornée du premier qui trouve un indice ou de tous
      res (agent/await [a1 a2] {:timeout-ms 20000 :cancel-on-timeout true})]
  (->> res
       (map #(select-keys % [:id :ok :summary :media]))))
```

### Primitives `agent/*` dans `eval`
| Primitive | Rôle |
| --- | --- |
| `(agent/group "name" opts)` | Crée un workspace `/void/groups/<gid>/` et retourne `gid`. |
| `(agent/fork {:goal ... :allowed ... :group ...})` | Fork synchrone CoW (équivalent `fork_distill`, coût KV ≈ 0). |
| `(agent/spawn {:goal ... :fork true\|false :group ... :allowed ... :budget-ms ... :thinking-budget N :latent-steps N :include-entropy true :schema ...})` | Lance un sous-agent async dans `TaskManager`, retourne `agent_id`. |
| `(agent/pmap items spec-fn {:concurrency N :timeout-ms ... :cancel-on-timeout true})` | **Map-Reduce zero-fork-cost** : fan-out CoW (`cache_policy: "ephemeral"`, auto-cappé sur `capabilities.max_slots` / `slots_free`), attend tous les résultats et parse/valide chaque sortie structurée contre `:schema` (`response_format: json_schema` si supporté, sinon validation `tau`). |
| `(agent/list)` / `(agent/status id)` | Lit le snapshot live (`phase`, `step`, `last_tool`, `elapsed_ms`, `tokens`, `live_tail`). |
| `(agent/send id msg)` | Envoie un message direct dans `/void/agents/<id>/inbox` (steering / question). |
| `(agent/post grp msg)` | Poste sur `/void/groups/<grp>/board` + notifie les membres du groupe. |
| `(agent/read-board grp {:since 0})` | Lit les messages structurés du groupe (`[{:seq :from :ts :text}]`). |
| `(agent/await ids {:timeout-ms ... :mode :all\|:any :cancel-on-timeout true})` | Attend sans busy-loop (`std.Io.Condition`), préemptible sur `cancel_flag`. |
| `(agent/cancel id)` | Coupe l'agent de façon **ciblée** : envoie `POST /v1/cancel {"request_id": "..."}` (via `X-Request-Id`, si `capabilities.cancel_by_request_id == true`, cf. `neutrino#141`), sinon ferme uniquement la socket TCP du worker sans jamais tuer les agents frères ni le parent. |

### Discussion inter-agents (pair-à-pair & groupe)
- **Parent <-> Enfant** : via `(agent/send id ...)` / `/void/agents/<id>/inbox` et `/void/agents/<id>/status`.
- **Pair <-> Pair dans un groupe** : les agents membres d'un même `group_id` partagent `/void/groups/<gid>/board` (discussion), `/void/groups/<gid>/shared/` (artefacts) et `/void/groups/<gid>/media/` (images).
- **Injection non-intrusive** : quand un message arrive dans `/void/self/inbox` ou sur un `board` suivi, il est livré au sub-agent au début de sa prochaine étape (mécanisme existant de `message_task` dans [src/core/tasks.zig](../src/core/tasks.zig)), sans jamais casser son préfixe KV.

### Garde-fous anti-fork-bomb & cascade
- **`max_agent_depth = 2`** (configurable) : empêche une récursion infinie d'agents qui spawnent des agents.
- **`max_active_agents = 4`** par session (aligné sur les slots `neutrino`).
- **Héritage strict de permissions** : un agent enfant ne peut jamais recevoir plus de tools dans `:allowed` que son parent (`child.allowed ⊆ parent.allowed`).
- **Héritage strict de budget & annulation en cascade** : `child.deadline <= parent.deadline`, et annuler un parent ou un groupe annule instantanément tous ses descendants (y compris `POST /v1/cancel`).

---

## 6. Multimodal-First (`ImageRef` en valeur de première classe)

Les images ne sont **jamais** manipulées comme d'énormes chaînes base64 dans le code Lisp. Elles sont représentées par un type natif léger **`ImageRef`** qui référence un blob stocké en RAM dans `/void/.../media/`.

```clojure
;; Un ImageRef est une valeur Lisp légère inspectable :
;; #img{:id "m-03" :path "/void/self/media/m-03.png" :mime "image/png" :w 1024 :h 1024 :bytes 184220}
```

### Primitives `img/*` dans `eval`
| Primitive | Rôle |
| --- | --- |
| `(img/load path)` | Charge un PNG/JPEG depuis le workspace disque, `/void/self/media/`, `/void/agents/<id>/media/`, ou `/void/groups/<gid>/media/` -> `ImageRef`. |
| `(img/save img "/void/groups/g1/media/best.png")` | Publie/partage l'image (zero-copy refcount sur le blob RAM). |
| `(img/info img)` | Retourne `{:w :h :mime :bytes :path}` sans charger le pixels en contexte. |
| `(img/score img "critère")` ou `(img/score img ["c1" "c2" ...])` | Appelle `POST /v1/vision/score` (`VQAScore` 1-pass `neutrino`, déjà câblé dans [media_routes.zig](../src/daemon/media_routes.zig)) : **1 seul encodage ViT + N lectures de logits en 1 passe** -> `f64` ou `[f64 ...]` dans `[0.0, 1.0]`. |
| `(img/generate {:prompt ... :seeds [1 2 3 4] \| :n 4})` / `(img/edit img {:prompt ...})` | **Macro-batch natif `neutrino` (`#112`/`#113`/`#131`)** : 1 seul appel HTTP vers `/v1/images/generations` (1 fenêtre `VramArbiter`, 1 encodage texte, macro-batch DiT IMMA) -> `ImageRef` (si 1) ou `[ImageRef ...]` (si `:seeds` / `:n > 1`). Pré-déclare le workflow VRAM via `/v1/vram/workflows` quand chaîné avec `img/score` pour éviter les va-et-vient de résizing MoE. |
| `(img/crop img {:x :y :w :h})` / `(img/resize img {:max-dim 512})` | *(Lot 4 / optionnel)* Manipulation légère (ex. zoom sur une zone d'écran avant inspection VLM). |
| `(img/view img)` ou `(img/view [img1 img2])` | **Projette explicitement l'image dans le contexte visuel du VLM** au retour du tool call (cap dur : max `4` images par `eval`). |

### Exemple de boucle multimodale complète (1 seul macro-batch, zero bloat de contexte)
```clojure
;; Générer 4 images en 1 seul appel macro-batch -> scorer multi-critères -> montrer uniquement la meilleure au VLM
(let [imgs   (img/generate {:prompt "minimalist cybernetic owl logo" :seeds [1 2 3 4]})
      scored (->> imgs
                  (map (fn [im]
                         (let [s (img/score im ["clean minimalist cybernetic owl logo"
                                                "sharp vector lines, no text artifacts"])]
                           {:img im :score (/ (+ (first s) (nth s 1)) 2.0) :details s})))
                  (sort-by :score)
                  (reverse))
      winner (:img (first scored))]
  (def best-logo winner)
  (img/save winner "/void/groups/brand/media/winner.png")
  (img/view winner)
  {:scores (map :score scored) :winner (:path winner)})
```
- Le VLM **ne paie les vision tokens que pour la gagnante** (1 image au lieu de 4),
- Aucun base64 ne transite dans le texte,
- Un agent critique dans `/void/groups/brand/` peut immédiatement charger et inspecter `/void/groups/brand/media/winner.png` en zero-copy.
- Les blocs `type: "image"` renvoyés par `(mcp/call ...)` (ex. Blender, navigateur, `image_verifier`) sont automatiquement enregistrés dans `/void/self/media/` et retournés comme `ImageRef` dans la valeur Lisp (au lieu de spammer automatiquement le VLM si le script veut juste les filtrer/scorer d'abord).

---

## 7. Dialecte & Sémantique (`src/lisp/`)

### Sous-ensemble **Clojure / EDN pur**
- **Littéraux** : `nil`, `true`, `false`, `i64`, `f64`, `"string"`, `:keyword` (fonction getter `(:id m)`), `[vec]`, `{:k v}` (virgules = whitespace), `#(...)` (fonction anonyme courte), `#img{...}` (`ImageRef`).
- **Special forms** : `def`, `defn` (local à l'eval), `defn!` (persistant explicite, AST pur sans closure mutable), `undef`, `let`, `fn`, `if`, `when`, `cond`, `do`, `and`, `or`, `->`, `->>`, `load`, `try` (léger, pour erreurs d'expression/type ; les actions `tool/call` / `mcp/call` / `agent/*` retournent des maps Result `{:ok true/false ...}`).
- **Primitives data (~42 fonctions Clojure standard)** :
  - **Maps / accès** : `get`, `get!`, `get-in`, `get-in!`, `assoc`, `assoc-in`, `dissoc`, `merge`, `select-keys`, `keys`, `vals`, `contains?`, `update`
  - **Collections** : `map`, `filter`, `remove`, `reduce`, `keep`, `mapcat`, `flatten`, `distinct`, `take`, `drop`, `first`, `rest`, `last`, `nth`, `count`, `empty?`, `conj`, `concat`, `sort-by`, `group-by`, `frequencies`, `partition`, `zipmap`, `some`, `every?`, `into`, `range`, `reverse`
  - **Strings, Regex (NFA linéaire) & JSON** : `str`, `subs`, `join`, `split`, `trim`, `lower-case`, `upper-case`, `includes?`, `starts-with?`, `ends-with?`, `replace`, `re-find`, `re-seq`, `re-matches` (mini moteur NFA linéaire pure Zig ~200 L, garanti $O(n \cdot m)$ sans ReDoS, partagé avec `void/grep`), `json/parse`, `json/encode`
  - **Maths & logique** : `=`, `not=`, `<`, `<=`, `>`, `>=`, `+`, `-`, `*`, `/`, `mod`, `min`, `max`, `not`, `nil?`, `some?`
  - **Introspection, ressources & fraîcheur** : `type`, `shape`, `env`, `bytes`, `meta`, `fresh?`, `sys/status` (`{:ctx-pct :compactions :slots-free :vram-free-mib}` lu depuis la télémétrie daemon `neutrino`), `help`

### Type-safety pragmatique
1. **Typage fort à l'exécution** : zéro coercion silencieuse (`(+ "1" 1)` -> erreur typée ligne/colonne).
2. **Nil-safety + accès strict** : `get` / `get-in` / `:kw` sont nil-safe ; `get!` / `get-in!` échouent explicitement si une clé manque.
3. **`(shape x)`** : résume toute structure en schéma compact (`vec[142] of {id: int, title: str, img: image?}`) + `(assert-shape x ...)` optionnel.
4. **Validation `inputSchema`** avant chaque `(mcp/call ...)`.

---

## 8. Persistance inter-tours — REPL Data-Only (`ValueStore`), `defn!` & Invalidation de cache

### Persistance maîtrisée (data + `defn!` optionnel)
- `(def issues ...)` + `*1`, `*2`, `*3` stockent des valeurs **pures immuables** (JSON/EDN + `ImageRef`) dans `AgentWorkspace.bindings` (LRU borné : `16 MiB` / `32` vars par agent).
- **Fonctions réutilisables (au choix du modèle, jamais systématique)** :
  - `(defn helper [x] ...)` reste **éphémère** (local à l'invocation `eval` courante, zéro pollution mémoire).
  - `(defn! helper [x] ...)` persiste explicitement une fonction pure dans `ValueStore` sous forme d'**AST immuable sans capture de closure mutable** (visible dans `/void/self/env`, supprimable via `(undef helper)`).
  - Pour les scripts plus longs ou itératifs, le modèle écrit dans `/void/self/scratch/*.clj` et charge via `(load "scratch/lib.clj")`.

### Fraîcheur, Provenance & Invalidation de cache (Staleness-Awareness)
Pour éviter qu'un modèle raisonne sur des données périmées mises en cache plusieurs tours plus tôt, chaque entrée de `ValueStore` porte un **en-tête de provenance et de fraîcheur** léger :
- `created_turn` + `created_at_ms` (âge en tours et wall-clock),
- `ttl_ms` optionnel (ex. `(def issues {:ttl-ms 60000} (mcp/call ...))` ; défaut informatif sur les données MCP après ex. `5 min` ou `5` tours),
- `provenance` tracée automatiquement pendant l'évaluation :
  - `:file` (`path` + `mtime_ns` / `size` au moment du `read`),
  - `:void` (`path` + `rev` du fichier `/void/`),
  - `:mcp` (`server` + `tool`),
  - `:bash` (commande),
  - `:derived` (noms des bindings parents lus pendant le calcul — **propagation transitive**).

#### Détection automatique d'expiration
1. **Fichiers disque & `/void/` (invalidation exacte)** : tout `edit` / `void/write` / `void/update` sur un chemin `P`, ou un changement de `mtime` disque sur `P` détecté au début de l'eval, marque immédiatement les bindings dépendants (et leurs dérivés) en `STALE (file-modified)`.
2. **Post-`bash` (effet de bord possible)** : un `bash` réussi marque les bindings `:bash` en `MAYBE_STALE (post-bash)` et déclenche une re-vérification `stat` (`< 10 µs`) des bindings `:file`.
3. **MCP & TTL** : dépassement de `ttl_ms` -> `STALE (ttl-expired)` ; un appel MCP ultérieur sur le même serveur (potentiellement mutatif) -> `MAYBE_STALE (server-called)`.

#### Visibilité non-silencieuse (sans bloquer la comparaison)
- `/void/self/env` et le footer `env:` affichent l'état de fraîcheur :
  `env: issues(48K, 6m, STALE:ttl) cfg(2K, STALE:file-modified) *1(12K, fresh)`
- **Warning automatique à la lecture** : si un script lit un binding `STALE` ou `MAYBE_STALE`, l'exécution continue (utile pour faire un diff avant/après !) mais le retour d'`eval` préfixe un avertissement explicite :
  `[warn: read stale binding 'cfg' (src/core/root.zig modified at turn 7; cached at turn 4)]`
- **Vérification programmatique** : `(fresh? 'issues)` et `(meta 'issues)` permettent d'écrire des caches auto-rafraîchissants :
  ```clojure
  (if (fresh? 'issues) issues (def issues {:ttl-ms 120000} (mcp/call "github" "list_issues" {:state "open"})))
  ```

### Auto-spill anti-bloat du contexte LLM
Quand le résultat final d'un `eval` dépasse `4 KiB`, la valeur complète reste dans `*1` et seul un résumé compact rentre dans le contexte LLM :
```text
[spilled -> *1 | 48.2 KiB | shape: vec[142] of {id: int, title: str, state: str}]
preview (2/142): ...
Next: (eval {:code "(->> *1 (take 5))"})
env: *1(48.2K, fresh) issues(48.2K, fresh) best-logo(image 1024x1024)
```
Le modèle peut relire `*1` ou `issues` sur les tours suivants sans jamais refaire l'appel MCP lourd.

---

## 9. Actions (`tool/call` & `mcp/call`), `ToolGate`, `:dry-run` & `McpPool`

- `(tool/call "read" {...})`, `(tool/call "edit" {...})`, `(tool/call "bash" {...})`, `(mcp/servers)`, `(mcp/tools "srv")`, `(mcp/schema "srv" "tool")`, `(mcp/call "srv" "tool" {...})`, `(mcp/batch [...])`.
- **Garde-fous unifiés (`ToolGate`)** :
  - Respect strict de `allowed_tools` / `tool_mode`,
  - Hooks `pre_tool` / `post_tool` (`hooks.zon`) exécutés pour chaque appel interne,
  - Anti-récursion `eval -> eval` bloquée,
  - **Mode `:dry-run true`** (`eval { code|file, dry_run: true }`) : les lectures (`read`, `void/read`, `mcp/tools`, `img/score`) s'exécutent réellement, mais toute action à effet de bord (`edit` disque, `bash`, `mcp/call` mutatif, `img/generate`) est interceptée par `ToolGate` et retournée comme un **plan simulé** `[{:tool :args :preview}]` sans rien modifier.
- **`McpPool` persistant côté daemon** : connexion lazy réutilisée entre tours/agents/subagents + `mode` par serveur dans `mcp.zon` (`.direct` | `.eval` | `.both`).

---

## 10. Budgets d'exécution & Cut à la volée

| Dimension | Défaut | Plafond dur daemon | Mécanisme de coupe |
| --- | --- | --- | --- |
| `max_steps` | `50_000` | `500_000` | Décrémenté à chaque step AST |
| `timeout_ms` | `15_000` ms | `120_000` ms | Deadline transmise aux sous-appels (`bash`, MCP, `agent/await`) |
| `max_mem_bytes` | `8 MiB` | `32 MiB` | `BoundedAllocator` sur l'`ArenaAllocator` de l'eval |
| `max_calls` | `16` | `64` | Plafond d'appels `tool/call` + `mcp/call` + `img/generate` |
| `max_agents` | `4` | `8` | Plafond d'agents simultanés + `max_agent_depth = 2` |
| `max_depth` | `64` | `128` | Profondeur de pile Lisp |

- **`cancel_flag` & annulation ciblée `X-Request-Id`** : `cancel_flag` est vérifié à chaque step (`< 10 µs`) et propagé aux sous-appels + agents enfants. Chaque appel LLM envoie un header `X-Request-Id` (UUID) : l'annulation ciblée utilise `POST /v1/cancel {"request_id": "..."}` lorsque `GET /v1/capabilities` annonce `cancel_by_request_id: true` (`neutrino#141`), et retombe sinon sur la fermeture seule de la socket TCP du worker (évitant qu'un timeout sur 1 worker `agent/pmap` n'annule ses frères ou le parent).
- **Cut propre** : les `(def ...)` déjà évalués avant la coupure restent commités ; diagnostic structuré (`cut_reason`, `steps`, `elapsed_ms`, `calls`, `committed_defs`).

---

## 11. Découpage en modules & Tickets envisagés

```text
src/
├── lisp/
│   ├── root.zig          # EvalConfig, EvalBudget, EvalResult, HostBridge
│   ├── value.zig         # Value immuable (incl. ImageRef), BoundedAllocator, (shape x), JSON <-> Value
│   ├── parser.zig        # Lexer + Parser EDN / Clojure-subset avec ligne/col
│   ├── regex.zig         # Mini moteur regex NFA linéaire pure Zig (~200 L, sans ReDoS)
│   ├── eval.zig          # Evaluateur step-bounded, special forms, defn!, try, cancel_flag
│   └── builtins.zig      # ~42 primitives Clojure pures + tests / OOM / fuzz
├── voidfs/
│   ├── root.zig          # VoidFS RAM (/void/manual, /void/self, /void/agents, /void/groups), quotas, CAS
│   ├── history.zig       # Vue RO streamée sur src/store/ JSONL (compaction-aware + interface :mode RAG)
│   ├── store.zig         # ValueStore LRU + provenance + détection staleness (mtime/rev/TTL) + defn!
│   └── media.zig         # MediaStore RAM refcounté (ImageRef, zero-copy share, LRU)
├── daemon/
│   └── mcp_pool.zig      # Pool MCP persistant + lazy connect + reconnect + clean shutdown
└── core/
    └── eval_bridge.zig   # HostBridge -> ToolGate + VoidFS + MediaStore + TaskManager + McpPool
```

### Découpage validé en 5 tickets
1. **Ticket A — `src/voidfs/` : `/void/` RAM VFS + `MediaStore` + `/void/manual/` + `/void/self/history/`**
   - `/void/manual/*` (doc statique progressive), `/void/self/` (scratch, status, compaction, streaming `history/` depuis `src/store/` avec interface `:mode` prête pour futur RAG `neutrino`), `/void/agents/<id>/`, `/void/groups/<gid>/`, vue racine `read "/void"`, `MediaStore` refcounté + **clone CoW au fork**, alias (`scratch/`, `@id/`, `#gid/`), `update` atomique & `grep` RAM, montage dans `read`/`edit`, quotas & tests OOM.
2. **Ticket B — `src/lisp/` : Runtime Clojure-EDN pur, `regex.zig` NFA, `ImageRef` & préemption**
   - Parser, `Value` + `ImageRef` + `(shape x)`, `regex.zig` NFA linéaire, évaluateur à budgets + `try` + `defn!` + `cancel_flag`, primitives stdlib, tests unitaires / fuzz / OOM.
3. **Ticket C — Tool `eval` + `ValueStore` (staleness-aware) + `ToolGate` (`tool/call`, `mcp/call`, `:dry-run`)**
   - Câblage `eval` dans `core/`, `(def ...)` / `(defn! ...)` + `*1..*3` + auto-spill + provenance/staleness (`fresh?`, `meta`, warnings automatiques), garde-fous `allowed_tools` + `hooks.zon` + **mode `:dry-run`**, auto-capture des blocs `image` MCP en `ImageRef` + `(img/view ...)`.
4. **Ticket D — Contrôle & discussion inter-agents (`agent/*`, `agent/pmap`, CoW fork) & multimodal `neutrino`**
   - `agent/group` (`cache_namespace: "grp:<gid>"` + `DELETE /v1/cache/namespace/...`), `agent/fork` (`POST /v1/sessions/:id/fork` + `/merge`), `agent/spawn`, **`agent/pmap`** (`cache_policy: "ephemeral"`, auto-cap sur `capabilities.max_slots`, `:thinking-budget`, `:latent-steps`, `:include-entropy`, `:schema` -> `response_format: json_schema` avec fallback validation locale), `agent/status`, `agent/send`, `agent/post`, `agent/await`, `agent/cancel` (ciblé via `X-Request-Id` + `POST /v1/cancel {"request_id": ...}` quand `cancel_by_request_id: true`, sinon fermeture TCP seule), **`(sys/status)`**, `img/score` multi-critères (`/v1/vision/score`), `img/generate` macro-batch `:seeds`/`:n` + `/v1/vram/workflows`, convergence de `fork_distill`/`delegate_async`/`message_task` sur `VoidFS`.
5. **Ticket E — `McpPool` persistant + `/void/scripts/` + Observabilité TUI (`/void` & `/usage`)**
   - Pool MCP persistant dans `daemon`, `.mode = .direct | .eval | .both` dans `mcp.zon`, `(mcp/batch ...)`, montage RO **`.tau/scripts/` -> `/void/scripts/`** + commande `/void promote`, commande `/void` + visibilité groupes/boards/RAM/staleness et sous-appels `eval` dans le Live Agent Inspector & `/usage`.

---

## 12. Décisions actées

| Sujet | Décision |
| --- | --- |
| Nom du tool | `eval` (court, neutre, faible coût en tokens). |
| Images MCP dans `eval` | Stockées automatiquement en `ImageRef` dans `/void/self/media/` ; affichage au VLM **explicite** via `(img/view im)` (cap 4 images/eval). |
| Persistance fonctions | `(defn ...)` local par défaut ; `(defn! ...)` persistant explicite (AST pur sans closure mutable) ou fichiers `/void/self/scratch/*.clj` + `(load ...)`. |
| Invalidation cache | Provenance tracée (mtime disque, rev `/void/`, serveur MCP, TTL, dérivations) + statut `STALE`/`MAYBE_STALE` visible dans `env`, warning automatique à la lecture, `(fresh? 'x)` / `(meta 'x)`. |
| Gestion d'erreurs | Retour Result `{:ok true/false ...}` sur `tool/call`, `mcp/call`, `agent/*` + `(try ...)` léger pour erreurs de code. |
| Regex | Mini moteur NFA linéaire pure Zig (`src/lisp/regex.zig`, ~200 L, garanti sans ReDoS) partagé avec `void/grep`. |
| Map-Reduce & Fork CoW | `(agent/pmap ...)` avec `:schema` + auto-cap sur slots libres `neutrino` ; clonage **CoW** de `ValueStore` + `MediaStore` lors des forks. |
| Simulation & Ressources | Mode `:dry-run true` dans `ToolGate` (plan d'actions sans effets de bord) ; `(sys/status)` + `/void/self/status` exposent `ctx-pct`, `slots-free`, `vram-free-mib`. |
| Playbooks projet | Promotion `/void/self/scratch/*.clj` -> `.tau/scripts/*.clj` (`/void promote`), monté en RO dans `/void/scripts/`. |
| Compatibilité tools existants | `fork_distill`, `delegate_async`, `task_status`, `message_task`, `cancel_task` conservés et adossés à la même infra `VoidFS` + `TaskManager`. |
| Extension RAG `neutrino` | Interface `:mode :lexical \| :semantic \| :hybrid` prévue dès V1 dans `history/search` (fallback `:lexical` tant que `neutrino` n'expose pas la primitive RAG). |
| Quotas par défaut | `scratch`: 4 MiB, `groups`: 8 MiB, `media`: 32 MiB, `ValueStore`: 16 MiB (32 vars), `auto-spill`: 4 KiB, `eval`: 50k steps / 15s / 8 MiB / 16 calls / 4 agents / depth 2. |
