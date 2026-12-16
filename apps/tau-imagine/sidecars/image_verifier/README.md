# `tau` Image Verifier Sidecar (`tau#14`)

Lightweight **0 MiB GPU VRAM** CPU-only System-1 Image Decision & Verifier MCP stdio server for `tau` (`src/mcp/root.zig`).

Enforces `CUDA_VISIBLE_DEVICES=""`, `HIP_VISIBLE_DEVICES=""`, `ROCR_VISIBLE_DEVICES=""`, and `ORT_DISABLE_ALL_ACCELERATORS="1"` before importing any ML library so the RTX 3090 stays free for the hot DiT / LLM.

## Exposed MCP Tools

1. **`verify_ocr(image_path, expected_texts?, ideogram_json?)`**
   - Runs `RapidOCR` (`PP-OCRv4` ONNX on CPU) when installed (graceful fallback otherwise).
   - Returns detected strings with normalized `0-1000 [y0, x0, y1, x1]` bboxes, exact/normalized match & Levenshtein edit-distance scores, Ideogram planned-vs-detected bbox `IoU`, and a watermark / text-clutter flag.
2. **`detect_regions(image_path, queries=["face","hand","person"], max_results=6, auto_crop=false, crop_dir?)`**
   - Runs `YOLOv8n` on CPU reusing weights in `/home/vsidot/probe/imagine-agent/models/detect/` (`face_yolov8n.pt`, `hand_yolov8n.pt`, `person_yolov8n-seg.pt`, override via `TAU_DETECT_MODELS_DIR`).
   - Returns `0-1000 [y0, x0, y1, x1]` bboxes, per-label counts, and optional padded auto-crop PNG paths.
3. **`score_candidates(image_paths, prompt, ref_paths=[], top_k=2, min_diversity_dist=0.08)`**
   - Ranks Best-of-N draft candidates using `SigLIP 2` (`open_clip`) + `DINOv2` (`timm`) on CPU (with deterministic perceptual fallback in minimal environments).
   - Computes reference/edit drift cosine similarity vs `ref_paths` and enforces minimum pairwise cosine distance (`min_diversity_dist`) between the `top_k` survivors.
4. **`scrub_web_refs(candidates, query, min_side=384, max_keep=3)`**
   - Filters SearXNG web image candidates by resolution (`min_side`), aspect ratio, stock-watermark metadata & OCR clutter, and `SigLIP 2` similarity to `query`.

## Setup

### Minimal (zero ML packages; PIL + NumPy fallback)

Works immediately with system `python3` if `pillow` and `numpy` are installed.

### Full CPU System-1 Stack (recommended venv)

```sh
cd /home/vsidot/dev/perso/zig/tau/apps/tau-imagine/sidecars/image_verifier
python3 -m venv .venv
.venv/bin/pip install --upgrade pip
# Install CPU-only PyTorch first (keeps 0 MiB GPU VRAM & avoids large CUDA wheels):
.venv/bin/pip install torch --index-url https://download.pytorch.org/whl/cpu
.venv/bin/pip install -r requirements.txt
```

Optional environment variables:
- `TAU_DETECT_MODELS_DIR`: directory containing `face_yolov8n.pt`, `hand_yolov8n.pt`, `person_yolov8n-seg.pt` (default: `/home/vsidot/probe/imagine-agent/models/detect`).
- `TAU_SIGLIP_MODEL` / `TAU_SIGLIP_PRETRAINED`: OpenCLIP model override (default: `ViT-B-16-SigLIP2` / `webli`).
- `TAU_DINO_MODEL`: `timm` DINOv2 model override (default: `vit_small_patch14_dinov2.lvd142m`).
- `TAU_FORCE_FALLBACK=1`: force deterministic perceptual fallback even when ML packages are installed.

## Configure in `tau`

Copy [mcp.example.zon](mcp.example.zon) into `~/.config/tau/mcp.zon` (or merge into `.servers`):

```zig
.{
    .servers = .{
        .{
            .name = "image_verifier",
            .exec = .{
                "python3",
                "/home/vsidot/dev/perso/zig/tau/apps/tau-imagine/sidecars/image_verifier/server.py",
            },
        },
    },
}
```

Verify `tau` discovers all 4 tools:

```sh
tau tools --json
```

## Test

```sh
python3 -m unittest discover -s /home/vsidot/dev/perso/zig/tau/apps/tau-imagine/sidecars/image_verifier -v
```
