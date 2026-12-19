# RFC — Shell Sandbox Kernel-First, Permissions `/void/self/permissions`, Juge IA & Mode AFK

> **Statut** : `ACCEPTED / v2` — RFC sœur de [RFC-eval-scratchpad.md](RFC-eval-scratchpad.md), alignée avec le retour moteur `neutrino` (`#141`, `#142`), prête pour ouverture des tickets dans `.tickets/`.
> **Portée** : `src/tools/sandbox.zig` (nouveau), `src/tools/permissions.zig` (nouveau), `src/core/`, `src/daemon/`, `src/protocol/`, `src/cli/`.

---

## 1. Objectifs & Contraintes `tau`

Sécuriser l'exécution de `bash` (appel direct ou via `(tool/call "bash" ...)` dans `eval`) et des accès hors-workspace **sans compromettre** les principes de `tau` :
1. **Zéro dépendance externe** (pas de Docker, pas de VM, pas de `bwrap` obligatoire) — pure Zig (`0.17.1`), single static binary Linux (`x86_64-linux-none`) + macOS (`aarch64-macos`).
2. **Latence sub-milliseconde (`< 1 ms`)** : utilisable à chaque commande `bash` et sur des fan-outs multi-agents (`agent/pmap`).
3. **Seamless au quotidien** : builds locaux (`zig build`, `git`, tests) fluides par défaut, mais protection stricte des secrets (`~/.ssh`, `~/.aws`, `~/.gnupg`), du réseau d'exfiltration et du control-plane `tau`.
4. **Permissions transparentes & explicites** : observables en RO par le modèle dans `/void/self/permissions`, configurables par scope (global / projet / session).
5. **Chaîne de décision évolutive** : `Policy` -> **Juge IA (`neutrino` JEV-like)** en mode `auto` -> **Utilisateur interactif** (avec support complet du **mode AFK** et du refus motivé).

---

## 2. Sandbox Kernel-First (`src/tools/sandbox.zig`)

### Politique abstraite (`SandboxPolicy`) compilée selon l'OS
Un seul modèle de politique compilé nativement côté kernel :

#### Linux (syscalls natifs Zig — zéro root, zéro `setuid`, `< 0.5 ms`)
Appliqué dans le fils juste avant `execve`, **dans cet ordre exact** :
1. **Verrouillage du control-plane via User + Mount Namespace** (car Landlock LSM est **100 % additif** et ne supporte pas de règle `DENY` sous un parent `RW`) :
   - `unshare(CLONE_NEWUSER | CLONE_NEWNS)` (mapping `uid/gid` vers soi-même, zéro privilège root requis),
   - `mount(MS_BIND)` puis `mount(MS_BIND | MS_REMOUNT | MS_RDONLY)` sur `<cwd>/.tau`, `<cwd>/.git/hooks`, et **`<cwd>/.git/config`** (indispensable : sans protéger `.git/config`, `git config core.hooksPath /tmp/tau-sb-<sid>/h` contourne `.git/hooks/` RO en 1 commande).
   - **Fallback si les user-namespaces non privilégiés sont désactivés sur l'hôte** (ex. AppArmor/sysctl restrictif) :
     - Option 1 (recommandée) : déplacer le stockage de la policy projet hors `<cwd>` (`~/.config/tau/projects/<sha256(cwd)>/permissions.zon`, hors portée Landlock),
     - Option 2 : énumérer les entrées top-level de `<cwd>` hors `.tau`/`.git` en `RW` (en documentant que la création de nouveaux fichiers directement à la racine du repo est alors refusée).
2. **Landlock LSM** (`landlock_create_ruleset`, `landlock_add_rule`, `landlock_restrict_self` + `prctl(PR_SET_NO_NEW_PRIVS, 1)`) :
   - **RW** : `<session_cwd>`, `/tmp/tau-sb-<sid>` (incluant les caches redirigés), et **`/dev/null`**.
   - **RO + Exec** : `/usr`, `/bin`, `/lib`, `/lib64`, `/etc` (fichiers publics), **`/dev/zero`**, **`/dev/urandom`**, **`/proc/self`**, toolchains déclarées (`~/.zvm`, `zig`, etc.) et chemins RO accordés par policy/grants.
   - **Non listé = refusé par défaut** : tout le reste de `$HOME` (`~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.config/*`, autres repos), socket `taud.sock`, et répertoire `store` JSONL.
   - **Réseau (ABI v4+, Linux ≥ 6.7)** : bloque `TCP connect` & `TCP bind` au niveau kernel quand `net = off`.
3. **Fallback / Renforcement réseau** : `CLONE_NEWNET` opportuniste (dans le même `unshare` quand autorisé) ou mini filtre `seccomp-BPF` (~30 instructions) pour couper aussi UDP/DNS sur kernels < 6.7 ou profil `strict`.
4. **Hygiène processus & anti-DoS** :
   - Nouveau process group (`setpgid`) + `PR_SET_PDEATHSIG(SIGKILL)` -> sur timeout ou `Ctrl+C`, `kill(-pgid, SIGKILL)` tue toute la sous-arborescence.
   - `rlimits` (`RLIMIT_NPROC`, `RLIMIT_FSIZE`, `RLIMIT_CPU`).
5. **Env allowlist & caches toolchains** : jamais d'héritage brut de `environ` ; strip automatique de tous les `*_API_KEY`, `*_TOKEN`, `AWS_*`, `GITHUB_TOKEN`, et injection propre :
   - `PATH`, `LANG`, `TERM`, `TMPDIR=/tmp/tau-sb-<sid>`,
   - **`ZIG_GLOBAL_CACHE_DIR=/tmp/tau-sb-<sid>/zig-cache`** et **`XDG_CACHE_HOME=/tmp/tau-sb-<sid>/cache`** (évite les `EACCES` immédiats de `zig build`, `cargo`, `uv`, `go`, `npm` sur `~/.cache` ; option `toolchain_cache_rw` dans `permissions.zon` si l'utilisateur souhaite monter `~/.cache/zig` en RW pour partager le cache entre sessions).

#### macOS (`aarch64-macos`)
- Génération dynamique d'un profil **Seatbelt** (`sandbox-exec -p ...`, ~25 lignes SBPL) traduisant la même `SandboxPolicy` (RW `<cwd>` + tmp + `/dev/null`, RO système/toolchains, DENY `<cwd>/.tau` / `.git/hooks` / `.git/config` / `taud.sock` / `~/.ssh` / `~/.aws` / `~/.gnupg`, DENY réseau si `net = off`).

### Protection du control-plane (non négociable)
Même en profil `workspace`, la sandbox maintient en **RO / inaccessible** :
- `<cwd>/.tau/permissions.zon`, `<cwd>/.tau/hooks.zon`, `<cwd>/.tau/mcp.zon`, `<cwd>/.tau/tools/*.zon`, `<cwd>/.git/hooks/*`, **`<cwd>/.git/config`**,
- le socket Unix de `tau daemon` (`taud.sock`) et le répertoire `store` JSONL.

Empêche un agent (ou une prompt injection) de modifier ses propres hooks/permissions, de détourner `core.hooksPath`, ou de contacter le daemon pour se débrider.

### 3 profils de base
| Profil | FS | Réseau | Usage |
| --- | --- | --- | --- |
| **`workspace`** *(défaut)* | RW `<cwd>` + tmp (hors control-plane), RO système/toolchains, DENY `$HOME` privé | **OFF** (ou allowlist proxy V2) | Agent principal au quotidien |
| **`strict`** | **RO** `<cwd>`, RW tmp uniquement | **OFF** | Sous-agents (`agent/pmap`, `agent/fork`), code non fiable |
| **`off`** | Non restreint (conserve `setpgid` + timeout) | ON | Opt-in explicite (`--sandbox=off`) |

**Annotation d'erreur sandbox** : si une commande échoue sur `EACCES`/`EPERM` (ou socket bloqué), `tau` annote la sortie (`[sandbox: blocked by policy 'workspace' — see /void/self/permissions]`) pour éviter les boucles d'essais aveugles.

**Évolution réseau V2 (proxy allowlist)** : garder le réseau direct 100 % bloqué dans la sandbox et exposer un micro-proxy HTTP/CONNECT sur un socket Unix dédié du daemon filtrant uniquement les domaines autorisés (`net:github.com`, `net:pypi.org`).

---

## 3. Permissions explicites à 3 portées & `/void/self/permissions`

### Fichiers `.zon` + grants RAM de session
1. **Globale** (`~/.config/tau/permissions.zon`) : profil par défaut, toolchains RO, mode guard (`ask` | `auto` | `strict`).
2. **Projet** (`<cwd>/.tau/permissions.zon`) : règles spécifiques au projet (ex. `fs_ro = .{ "../neutrino" }`, `net_allow = .{ "github.com" }`).
3. **Session / Discussion** (en RAM dans `SessionWorkspace`) : grants accordés à la volée pendant la session (révocables via `/perms`, effacés à la fin de la session).

```zig
// Exemple <cwd>/.tau/permissions.zon
.{
    .profile = .workspace,
    .fs_ro = .{ "../neutrino", "/home/vsidot/dev/thirdparty/zig" },
    .fs_rw = .{},
    .net_allow = .{},
    .guard = .ask, // .ask | .auto | .strict
}
```

### Vue RO synthétique dans `/void/self/permissions`
```text
profile: workspace | guard: auto | afk: false
fs.rw:   [/home/vsidot/dev/perso/zig/tau, /tmp/tau-sb-s1]
fs.ro:   [/usr, /bin, /lib, /etc, ../neutrino (project), /home/vsidot/dev/thirdparty/zig (global)]
fs.deny: [.tau/, .git/hooks/, .git/config, taud.sock, ~/.ssh, ~/.aws, ~/.gnupg]
net:     off (allowlist: [])
grants:  session=[net:github.com]
```
Le modèle connaît ses droits avant d'agir et peut cibler précisément une demande d'élévation si nécessaire.

---

## 4. Demande d'élévation granulaire & Chaîne de décision

### Contrat de demande d'élévation (dans `bash` / `edit` / `eval`)
Au lieu d'un `bypass: true` global, le modèle demande la **capability minimale + la raison** :
```json
{
  "cmd": "git fetch origin",
  "elevation": {
    "need": ["net:github.com"],
    "reason": "Récupérer origin/main pour comparer les commits upstream",
    "escalate": false
  }
}
```
Capabilities reconnues : `fs:ro:<path>`, `fs:rw:<path>`, `net`, `net:<domain>`, `sandbox:off` (dernier recours, marqué **`human_only`**).

### Chaîne de décision à 3 étages : `Policy -> Juge IA -> Utilisateur`

```text
Demande d'élévation { cmd, need, reason, escalate, agent_id }
  │
  ├─ [1] Policy & Grants existants (déterministe, 0 ms)
  │    ├── Déjà couvert (global / projet / session) ───────────────────► ALLOW
  │    └── Hard-deny absolu (taud.sock, .tau/permissions.zon) ─────────► DENY (denied_by: policy)
  │
  ├─ [2] Juge IA (`POST <neutrino>/v1/judge`, si guard == .auto et capability `judge` dispo)
  │    │   Contrat `neutrino` (`#141` V1 -> `#142` V2) :
  │    │   - V1 : 1-pass logit probe calibré sur le LLM actif en mode `ephemeral`/stateless
  │    │          (0 éviction/pollution du KV cache vivant de la session).
  │    │   - V2 : même contrat HTTP basculé sur micro-modèle dédié (`Jev-Shell` / `AgentGuard`,
  │    │          0 MiB au repos sous `VramArbiter`, `< 15 ms` warm) + Prompt Guard 2 (`#142`, CPU `< 2 ms`).
  │    │   Frontière de confiance explicite :
  │    │   - TRUSTED   : `{ user_goal, cwd, policy }`
  │    │   - UNTRUSTED : `{ cmd, need, reason }` (rédigés par le LLM principal après lecture MCP/FS !)
  │    ├── ALLOW (confiance haute, hors capabilities human_only) ──────► ALLOW (audité)
  │    ├── DENY (motif du juge retourné au modèle) ────────────────────► DENY (denied_by: judge)
  │    │     └─ si le modèle redemande avec `escalate: true` (1x max) :
  │    │          ├─ si afk == true ───────────────────────────────────► DENY (denied_by: afk)
  │    │          └─ sinon ────────────────────────────────────────────► [3] (affiche raison modèle + refus juge)
  │    └── UNCERTAIN ou capability `human_only` (sandbox:off, ~/.ssh) ─► [3]
  │
  └─ [3] Approbation Utilisateur (SSE `approval_required` + `POST /sessions/:id/approve`)
       ├── Si `afk == true` ou aucun client interactif connecté ───────► DENY (denied_by: afk)
       └── Sinon : modal 1-touche dans `tau chat` (non-bloquante) :
             [1] Allow once
             [2] Allow for session      (grant RAM -> visible dans /void/self/permissions)
             [3] Save to project        (ajoute dans .tau/permissions.zon)
             [4] Deny                   (refus sec)
             [5] Deny + reason          (champ texte court : explique POURQUOI au modèle)
```

### Contrats de retour structurés (zéro ambiguïté pour le modèle)
Chaque refus indique **qui** a refusé et **pourquoi** (identique en retour texte `bash` et en map Result dans `eval`) :

| Cas | `denied_by` | Message retourné au modèle |
| --- | --- | --- |
| **User AFK** | `:afk` | `permission denied (user AFK — unavailable to approve 'net:github.com'). Do not retry elevation; proceed with available permissions or report the blocker.` |
| **Refus user simple** | `:user` | `permission denied by user for 'net:github.com'.` |
| **Refus user motivé** | `:user` | `permission denied by user for 'net:github.com' — user reason: "utilise le repo local ../neutrino au lieu de git fetch".` |
| **Refus juge IA** | `:judge` | `permission denied by decision judge: "<motif>". You may adjust your approach, or set escalate=true once if user approval is truly required (when not AFK).` |
| **Refus juge + escalade en AFK** | `:afk` | `escalation denied (user AFK — unavailable to override judge refusal: "<motif>").` |
| **Hard-deny policy** | `:policy` | `permission denied by policy: control-plane path '<path>' cannot be bypassed.` |

### Anti-injection, Audit & Anti-spam
- **Frontière de confiance explicite sur le juge IA** : le juge ne lit jamais les sorties brutes `stdout`/fichiers/MCP, **et** traite explicitement `cmd`, `need` et `reason` comme **untrusted** (seuls `user_goal`, `cwd` et `policy` sont trusted). Un `reason` persuasif ne doit jamais outrepasser une commande dangereuse ou obfusquée (`base64 -d | sh`, `python -c`, `curl ... | bash`, redirection vers fichiers sensibles -> verdict `DENY` ou `UNCERTAIN`).
- **Capabilities `human_only`** : `sandbox:off`, lecture `$HOME` privé (`~/.ssh`, `~/.aws`, `~/.gnupg`), écriture `.tau/` / `.git/config` ne peuvent **jamais** être auto-approuvées par le juge (et sont donc systématiquement refusées en mode AFK).
- **Journal JSONL des décisions d'approbation (pour distillation V2)** : `tau daemon` enregistre localement (`~/.local/share/tau/approvals.jsonl`, opt-out possible) chaque tuple `{ts, user_goal, cmd, need, reason, judge_verdict, judge_confidence, human_decision, user_reason}` afin de calibrer / distiller un futur juge spécialisé V2 (`neutrino#142`) sur les vraies commandes de l'utilisateur.
- **Escalade plafonnée** : maximum **1** escalade (`escalate: true`) par `(cmd, need)` pour éviter tout harcèlement de l'utilisateur.
- **Sous-agents** : héritent d'un profil ≤ parent (par défaut `strict`) ; en mode interactif leurs demandes d'élévation sont taguées `[agent:<id>]`, et en mode AFK / sub-agent non-interactif elles reçoivent immédiatement `denied_by: :afk`.

---

## 5. UX `tau chat` & Protocole Daemon

### Protocole HTTP + SSE (`src/protocol/` & `src/daemon/`)
- Nouvel événement SSE `TurnEvent.approval_required` :
  `{ request_id, agent_id, tool, cmd, need, reason, judge_verdict?, judge_reason? }`.
- Endpoint `POST /sessions/:id/approve` :
  `{ request_id, decision: "allow_once" | "allow_session" | "allow_project" | "deny", user_reason?: string }`.
- Endpoint `POST /sessions/:id/permissions` (ou `/guard`, `/afk`) : toggle live `afk` / `guard` / révocation des grants de session.
- **Compatible tous clients** : fonctionne dans `tau chat`, mais aussi en vocal dans `tau-assistant` ou une future Web UI.

### Commandes TUI `tau chat`
- Modal d'approbation 1-touche (`1`/`2`/`3`/`4`/`5`, avec input texte inline pour `5` *"Deny + reason"*).
- `/perms` : affiche les permissions effectives + grants de session + permet de révoquer.
- `/afk on|off` : bascule instantanée du mode AFK (badge `AFK` visible dans la status bar).
- `/guard ask|auto|strict` : change le mode de garde à chaud (badge `sb:ws · auto` dans la status bar).

---

## 6. Découpage en tickets (suite de `RFC-eval-scratchpad.md`)

6. **Ticket F — `src/tools/sandbox.zig` : Sandbox Shell Kernel-First (Linux UserNS+BindRO+Landlock + macOS Seatbelt)**
   - Politique `SandboxPolicy` (`workspace` | `strict` | `off`), `unshare(CLONE_NEWUSER | CLONE_NEWNS)` + bind-mount RO sur `.tau`, `.git/hooks`, **`.git/config`** (avec fallback documenté si userns désactivé), Landlock LSM + `PR_SET_NO_NEW_PRIVS` + `/dev/null` RW + `/dev/zero`/`/dev/urandom`/`/proc/self` RO + TCP net deny (ABI v4+) + fallback `seccomp`/`CLONE_NEWNET`, `setpgid` + `PR_SET_PDEATHSIG` + `rlimits`, env allowlist + redirection `ZIG_GLOBAL_CACHE_DIR`/`XDG_CACHE_HOME`, protection `taud.sock`/store, profil Seatbelt macOS, tests unitaires & cross-compile Linux+macOS.
7. **Ticket G — `src/tools/permissions.zig` + Approvals TUI + Mode AFK + Client `POST /v1/judge` (`neutrino#141/#142`)**
   - Loader 3 portées (`~/.config/tau/permissions.zon`, `<cwd>/.tau/permissions.zon`, grants RAM de session), exposition RO dans `/void/self/permissions`, demande d'élévation granulaire (`need`/`reason`/`escalate`), contrats structurés (`:afk`, `:user` + `user_reason`, `:judge`, `:policy`), SSE `approval_required` + `POST /sessions/:id/approve`, modal 1-touche (`1..5`) + `/perms` + `/afk` + `/guard` dans `tau chat`, client `POST /v1/judge` (trusted/untrusted split + `human_only`) et log JSONL `approvals.jsonl`.
