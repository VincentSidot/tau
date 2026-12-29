---
id: 101
title: Imagine: an edit follows its source and is brought down to what fits, refusals included
status: CLOSED
priority: high
area: 
target: 
created: 2026-12-29
---

## Description

neutrino announces two limits for each model (neutrino `#182`): `max_pixels_now` for a new picture and `max_pixels_now_edit` for one made from another picture. The second is lower, since the source takes room beside it. Its promise: at or below that size, an edit is never refused for lack of room; above, it may be.

tau-imagine never reads the second (`grep pixels_now_edit apps src` finds nothing). Since `#97` an edit takes the size of its source, so large edits are now common.

Measured today with `qwen-image-2.1-turbo`, `max_pixels_now` 4300800 and `max_pixels_now_edit` 3211264: a 3840x2160 source, nothing chosen, was asked for at 2752x1552 (4.27 million). It went through this time, with 21.5 GB used on the card, but nothing guarantees it.

### Wanted

- `resolveEditSize` (`apps/tau-imagine/src/source_format.zig`) takes `min(max_pixels, max_pixels_now_edit)` as its ceiling, or `max_pixels_now` when neutrino does not give the other one. The same for every call that sends a source: `edit_image`, `refine_image`, the promotion at the end, `compose_layers`, `merge_candidates`, also when the format was chosen by the user or the director.
- A size chosen by the user above it: brought down to it with the same proportions, and the note of the tool says so in a few words.
- `GET /capabilities` of tau-imagine passes it on in `image.models[].sizes` (it does today: keep it).

**When neutrino refuses all the same** (the memory was taken in between), the numbers must not be lost. Today `tools_v1.zig` keeps only the `message` of the error, and `image_errors.zig:33` replaces it with "Keep a smaller draft or ask the user if they want to lower the resolution", without a size.

- On `vram_too_small`, read `fits` (neutrino #189), or `max_pixels_now_edit` / `max_pixels_now` with a neutrino that does not give it, and **ask again once by itself** at that size, same proportions, same seed, same choices. It costs no step of the model, and nothing had been drawn yet.
- The answer of the tool says what happened: "asked for 2752x1552, drawn at 2384x1344: no room for more now". The version keeps its real size.
- If the second try is refused too, or nothing fits: the error gives the agent the size asked for, the memory needed and free, and the largest size that would pass, so that it can choose or explain it to the user.
- The same for a new picture, and for the promotion at the end: there, the accepted draft is kept if the large one cannot be drawn.

**What the director knows, and what it does by default.** The user's rule: an edit follows the picture it starts from. The normal case is to ask for no format and no size, and tau handles the rest; the model may still force one when the request calls for it.

| case | format | size |
|---|---|---|
| nothing special asked | the source's | the source's, brought down on the fly to what fits |
| "lighter", "a quick try", or room is short | the source's | `megapixels`, chosen by the director |
| "make it a banner", "square for a profile" | `aspect`, chosen by the director | what fits in that format |
| the user set a format or a size in the interface | the user's | the user's, brought down to what fits |

- **The source is brought down with the result**, in memory only: the same size for both, so that the picture does not move (measured in neutrino #189: edges match at 0.94 when both have the same size, 0.47 when only the source is reduced). The file of the user is never changed, and the next edit starts again from the best version there is, not from a reduced copy.
- The descriptions of `edit_image` and `refine_image` say it in this order: leave `aspect` and `megapixels` out, the source is followed and reduced if needed; give `aspect` only when the user asks for another format; give `megapixels` to go lighter, or after a refusal, with the size it named. `aspect` alone never crops or stretches in silence: the model is told to extend or reframe the scene.
- The director is told the sizes that count, in the context of the turn: the real size of the source, and the largest edit that fits now (`source 0: 3840x2160; largest edit now: 2384x1344`). It does not have to guess.
- After a refusal that tau could not settle by itself, the director goes smaller by its own decision (never more than two tries for one picture), and says to the user in one sentence what size it was drawn at and why. It never gives up on a picture for a question of size when a smaller one would pass, and never changes the format to make it fit.
- The version records it, for the interfaces: `"asked": {"w", "h"}` when the size drawn is not the one wanted, and `"size_why": "fits" | "refused" | "director" | "user"`.

### Tests

Capabilities with both limits: an edit of a 3840x2160 source stays at or under the edit limit, in 16:9 within the rounding to 16; a new picture still goes up to `max_pixels_now`; an edit with `megapixels: 4` is brought down and says so; a simulated refusal with `fits` gives a picture at that size after one more request, and two refusals in a row an error with the numbers; without `max_pixels_now_edit`, today's result. With a real model: "make the sky warmer" on a 16:9 photo gives neither `aspect` nor `megapixels`; "make a square version for my profile" gives `aspect: "1:1"`; two edits in a row do not lose size; a simulated double refusal ends with a smaller picture and a sentence that says so.

## Log

- 2026-12-29 created (OPEN)
- 2026-12-29 OPEN -> CLOSED: tau-imagine edit ceiling max_pixels_now_edit, in-memory source downscale, automatic single fit-retry on vram_too_small, numeric refusal errors, director size context, and version asked/size_why provenance

## Attachments

## Code references

<!-- refs:auto — regenerated by tools/ticket.py; do not edit below -->
<!-- /refs:auto -->
