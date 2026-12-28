---
id: 57
title: Contract gaps left by #49, #52 and #54: advised values, profile guard, pairwise winner, user limits, updated_ts
status: CLOSED
priority: high
area: core
target: studio-m4
created: 2026-12-28
---

## Description

#49, #52 and #54 are closed, but five points of their contract are missing in the code as of `63687e7`. tau-studio is waiting for them. Each point below says what happens today, what must happen, and the test that proves it. Points 1, 2 and 5 were reproduced on the installed daemon; 3 and 4 were read in the code.

All five are independent and can land one by one. Do not close this ticket until the five tests exist and pass.

### 1. `GET /profiles/:model` must return the values neutrino advises (#52)

**Today**: `src/daemon/mode_routes.zig:165` builds `const advised: ProfileAdvised = .{};` and never asks neutrino. The answer is always `"advised":{"available":false}`, although neutrino #173 is installed and serves `defaults` for this very model on `GET /v1/models`.

**Wanted**: read `data[] | select(.id == model) | .defaults` from neutrino `GET /v1/models` (this never loads a model) and return:

```json
"advised": {
  "available": true,
  "reasoning_effort": "high",
  "temperature": 1, "top_p": 0.95, "top_k": 20, "min_p": 0,
  "max_tokens": null,
  "defaults": {
    "reasoning_effort": "high",
    "reasoning_efforts": ["off", "low", "high", "xhigh"],
    "sampling": {
      "thinking":     {"temperature": 1,   "top_p": 0.95, "top_k": 20, "min_p": 0},
      "non_thinking": {"temperature": 0.7, "top_p": 0.8,  "top_k": 20, "min_p": 0}
    },
    "source": {"thinking": "family", "non_thinking": "family"},
    "vram": {"budget_mib": 13312, "elastic": true, "min_mib": 0, "max_mib": 16640}
  }
}
```

- `advised.defaults` is neutrino's object **unchanged**: same keys, same values, unknown keys kept. Do not list the efforts in tau: they differ per model (`xhigh` on one, `max` on another).
- The flat fields are the `thinking` set, or the `non_thinking` set when the advised `reasoning_effort` is `off`.
- A value of `0` is a value. It must be sent as `0`, not dropped and not `null`.
- neutrino down, too old, or model unknown to it: `{"available": false}`, status 200, and the profiles are still listed. Two seconds at most.
- Never send these advised values upstream in a turn. They are for display only.

**Test**: mock neutrino with two models whose `reasoning_efforts` differ; compare `advised.defaults` with the JSON served. Then without `defaults`, then with neutrino down.

### 2. The `guard` of a profile must be applied (#52)

**Today**: `guard` is saved and returned, but nothing reads it. `EffectiveTurnParams` has no such field and `src/core/judge.zig` never sees it. With a profile whose guard is `strict` on the session, `GET /sessions/:id/permissions` still answers `"guard":"ask"`. The user believes they are protected and they are not.

**Wanted**: effective guard, computed at each turn and at each `GET /sessions/:id/permissions`:

1. what the user set on this session with `POST /sessions/:id/permissions`, if they did;
2. else the profile's `guard`, **only if it is as strict or stricter** than the one from `permissions.zon`;
3. else the one from `permissions.zon`.

- Order from strict to loose: `strict`, `ask`, `auto`, `disabled`. A looser profile is ignored, never an error.
- `PUT /profiles/:model/:id` accepts `ask`, `auto` or `strict` only. Anything else, `disabled` included, is a 400.
- `GET /sessions/:id/permissions` gains `"guard_source": "session" | "profile" | "config"`, and `"guard_ignored": "auto"` when a looser profile was ignored.
- Changing or removing the profile (`PATCH /sessions/:id`) takes effect at the next turn, and never erases a choice made by the user on the session.
- The KV prefix stays untouched, as for any guard change today.

**Test**: the full table of (session choice, profile, config), a command that needs approval refused without asking under a `strict` profile, `disabled` refused by `PUT`, profile removed and guard back to `permissions.zon`.

### 3. `audit_image` with `compare_with` must say which picture won (#54)

**Today**: the brief tells the auditor "Pick the winner" (`apps/tau-imagine/src/tools_director.zig:214`), but the strict schema (`director_store.zig:92`) has no field to answer with. The verdicts do not say which picture they are about, only `source` gets a record, and the comparison is lost.

**Wanted**, when `compare_with` is given:

- A schema of its own, used only for comparisons: `{"winner": "A"|"B", "reason": string, "a": <audit>, "b": <audit>}` where `<audit>` is today's object (`accepted`, `verdicts`, `summary`, `recommended_op`). Every active checklist id is judged for A **and** for B.
- Two records saved, `audits/iter_<A>.json` and `audits/iter_<B>.json`, each with its own verdicts. Both gain `"compared_with": <the other iteration number>` and `"winner": <iteration number>`. Numbers, not letters.
- The tool answers with the record of `source` at the top level, exactly as without `compare_with`, plus `compared_with`, `winner`, `reason`, and `"other": <record of the compared one>`.
- The loser's version gets `status: "dropped"`. The winner keeps its status, or becomes `kept` if its audit is accepted.
- One comparison counts for one round, not two. The stop rule uses the failed ids of the winner.
- Without `compare_with`, nothing changes: no new field.

**Test**: B wins and only A fails `c2`; check both files, the tool's answer, the `dropped` status and the number of rounds. Same comparison after a restart: rebuilt tracker equal to the live one.

### 4. The limits chosen by the user must win over the model (#54)

**Today**: `execSetPlan` (`tools_director.zig:65`) reads `args.drafts orelse ctx.tracker.limits.drafts`, same for `check` and `rounds`. If the model passes `drafts: 8` or `check: true` to `set_plan`, it overrides what the user asked for in the turn request. Also, `rounds: 0` means "no limit" (`tools_director.zig:258`, `limits.rounds > 0 and ...`), the opposite of what the user means.

**Wanted**: `limits` in the turn request is a ceiling. The model may do less, never more.

- `drafts` = min(user, model). `rounds` = min(user, model). `check` = user and model.
- `rounds: 0` means: check if `check` is on, but **never retouch alone**. The first rejected audit already ends with the "ROUND LIMIT REACHED" notice.
- When a turn brings `limits`, they also replace those in `plan.json`, before the first tool runs. A turn without `limits` keeps those of `plan.json`.
- Known to the model from the start: at the beginning of the turn, not only in the answer to `set_plan`, and without changing the position-0 prompt.
- When `check` is false, `audit_image` answers that the user does not want checks, and calls nobody.

**Test**: user `{drafts: 2, check: false, rounds: 0}` and model `{drafts: 8, check: true, rounds: 5}` give `2, false, 0` in the tracker and in `plan.json`; then a second turn with other limits; then `rounds: 0` with a rejected audit.

### 5. `updated_ts` must not move when a session is only renamed, pinned or filed (#49)

**Today**: `applyPatch` ends with `next.updated_ts = now_s` (`src/store/meta.zig:164`). Pinning a session from last month puts it on top of "Today" in every interface.

**Wanted**: `updated_ts` is the time of the **last node** of the session, as written in #49. `PATCH /sessions/:id`, auto-title and `POST /sessions/:id/title` leave it alone. A session without any turn has `updated_ts = created_ts`. Sessions already touched by a `PATCH` get their right value back from their last node, once, when they are next read.

**Test**: `PATCH` of each field and an auto-title leave `updated_ts` unchanged; a new turn moves it; plain, encrypted and private sessions.

### Out of scope

The still open #45, #48, #50, #51, #53 and #55. No change to neutrino: it already serves everything point 1 needs.

## Log

- 2026-12-28 created (OPEN)
- 2026-12-28 OPEN -> CLOSED: Closed all 5 contract gaps from #49/#52/#54: (1) GET /profiles/:model queries Neutrino GET /v1/models (<=2s) and preserves defaults verbatim & 0 values; (2) profile guard (ask|auto|strict only, 400 on disabled) enforced with session>profile>=config precedence + guard_source/guard_ignored; (3) pairwise audit_image schema, dual audit files, dropped/kept status, 1-round count & identical rebuild; (4) user limits ceiling over set_plan, rounds=0 stop on 1st reject, check=false short-circuit, per-turn directive; (5) updated_ts immutable on PATCH/auto-title with one-time self-heal from last node. All 5 tests pass under zig build qa.

## Attachments

## Code references

<!-- refs:auto — regenerated by tools/ticket.py; do not edit below -->
<!-- /refs:auto -->
