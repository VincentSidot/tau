---
id: 61
title: tau-imagine: a prompt writer with one official guide per image model
status: CLOSED
priority: high
area: apps
target: 
created: 2026-12-28
---

## Description

Each image model expects prompts written its own way, and its makers publish how. The director knows two lines about it today. Give it a real guide per model.

**Where it lives**: in tau (`apps/tau-imagine`), because this is where prompts are written. Interfaces only show and edit. Not a `SKILL.md` that the model may forget to open: the guide must be applied on every drawing.

### What the makers say

**Qwen-Image-2.1** (`prompt_rewrite/` in `QwenLM/Qwen-Image-2.1`, one instruction for drawing, one for editing)

- One paragraph, about 20 sentences, 400 to 500 words, **the same length for a short request as for a long one**. The model was made with long descriptions.
- Describes the finished picture in the present tense. No order, no "masterpiece", "8K", "award-winning".
- Order: medium, style and subject in the first sentence; background; then the frame zone by zone with 8 to 14 places named; each text to render in straight double quotes with place, weight and colour; the light in its own sentence; one closing sentence on the whole.
- The ratio is a separate field, never written in the text.
- Editing: name what changes, strongly; keep the rest in **one** sentence, without describing it again, or it drifts. For a face or a product, point at `<image1>` instead of describing it.
- Transparency: "This is an RGBA image with transparency. … The image has alpha channel and the background is transparent."

**Ideogram 4** (`docs/prompting.md` and `caption_verifier.py` in `ideogram-oss/ideogram4`)

- JSON only. Plain text "will not work".
- **The order of the keys matters**: `high_level_description`, `style_description`, `compositional_deconstruction`.
- `style_description`: `aesthetics`, `lighting`, `photo`, `medium`, `color_palette` for a photo; `aesthetics`, `lighting`, `medium`, `art_style`, `color_palette` otherwise.
- Elements: `type`, `bbox`, (`text`), `desc`, `color_palette`, in this order. Colours as `#RRGGBB` in capitals, 16 at most, 5 per element.

Our position-0 prompt leaves out `style_description` and adds an `aspect_ratio` key that this schema does not have. The page is about version 4: check what 4.6 expects.

### 1. A writer, apart from the director

- The director decides **what** (request, checklist, references, changes). A separate `POST /complete`, with the guide of the chosen model as system prompt, writes **how**. The director's context does not grow.
- `generate_image` and `edit_image` take `brief` (short). They call the writer, then draw. `prompt` stays accepted and skips the writer, for a prompt already in the right form or typed by the user.
- The writer gets the brief, the checklist, the texts to render, the format, the trigger words of the LoRAs, and the pictures for an edit. It answers `{prompt, aspect}`. An aspect chosen by the user always wins.
- Texts to render and named things of the request must all be in the result. Checked in code; one retry with what is missing, then the brief is used as is.
- Same brief, model and guide: the written prompt is reused. A retouch changes only the sentence concerned.
- `iter_NN.json` keeps `brief`, `prompt`, `guide:{id,version}`.

### 2. Guide files

- `apps/tau-imagine/guides/<family>.draw.md` and `.edit.md`, embedded in the binary, with a header: `family`, `version`, `sources`, `checked` (date).
- **Written in our own words from the sources.** The Qwen texts are under the Qwen Research License: no copy in the repo without its notices. The Ideogram ones are Apache 2.0.
- `~/.config/tau/image-guides/` wins over the embedded ones. This is where a person adjusts them, or drops the official text.
- `GET /image-guides`, `GET|PUT|DELETE /image-guides/:id`; DELETE goes back to the embedded one.
- A model without a guide uses the one of its family, else a short generic one, and says so.

### 3. Keeping up to date

`tau-imagine guides check` fetches the declared sources, tells which changed since `checked`, and shows the difference. **Nothing from the internet is ever applied by itself**: a guide is an instruction given to the model, so a person reads it first.

### 4. Ideogram check before the GPU

Extend `lintIdeogramJson`: unknown or missing keys, order of the keys, hex format, palette sizes, boxes in range. What can be put right without changing the meaning (order, capitals) is put right silently.

### 5. Prove that it is better

Fixed set of 12 requests (photo, portrait, poster with text, logo, interface, sticker with transparency, edit of one object, edit of a text, three references, wide scene, very short, very long), 2 seeds each, with and without the writer, scored by `audit_image compare_with` and by eye. Results in the log of this ticket. The writer becomes the default for a model only if it wins there.

### Tests

- The guide used is the one of the model that draws, including with `auto`.
- A text asked in quotes always reaches the prompt, letter for letter.
- A file in `~/.config` wins; DELETE brings the embedded one back.
- `prompt` given: the writer is not called.
- An unreachable source in `guides check` changes nothing.

## Log

- 2026-12-28 created (OPEN)
- 2026-12-28 note: Implemented sections 1-4 (embedded guides in apps/tau-imagine/src/guides/, ~/.config/tau/image-guides/ override + GET/PUT/DELETE /image-guides, dedicated prompt_writer via POST /complete with verbatim quote verification + retry/fallback + cache, extended ideogram_lint with silent key-order & uppercase-hex normalization, tau-imagine guides list/check CLI) and all 5 unit tests (zig build qa green). Kept OPEN pending section 5 live GPU 12-request A/B benchmark.
- 2026-12-28 OPEN -> CLOSED: Closed per user request: sections 1-4 (prompt writer, embedded+override image guides, CRUD API, guides check CLI, ideogram lint, and all unit tests) implemented and deployed in commit 868a516.

## Attachments

## Code references

<!-- refs:auto — regenerated by tools/ticket.py; do not edit below -->
<!-- /refs:auto -->
