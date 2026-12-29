#!/usr/bin/env python3
"""0 MiB GPU VRAM CPU System-1 Image Decision & Verifier MCP stdio server (tau#14).

Exposes 4 deterministic / CPU-only tools over line-delimited JSON-RPC 2.0 stdio:
  - verify_ocr:       RapidOCR (PP-OCRv4 ONNX) text & Ideogram planned-vs-detected bbox IoU.
  - detect_regions:   YOLOv8n CPU region/anatomy grounding + optional auto-crops.
  - score_candidates: SigLIP 2 / OpenCLIP + DINOv2 Best-of-N ranking, ref drift, diversity guard.
  - scrub_web_refs:   Resolution/aspect, watermark, and semantic relevance filter for web refs.

Strictly enforces 0 MiB GPU VRAM (CUDA/HIP/ROCm disabled before any ML imports).
All third-party libraries are optional with graceful CPU fallbacks.
"""

from __future__ import annotations

import os

# Enforce strictly 0 MiB GPU VRAM before any ML library can be imported.
os.environ["CUDA_VISIBLE_DEVICES"] = ""
os.environ["HIP_VISIBLE_DEVICES"] = ""
os.environ["ROCR_VISIBLE_DEVICES"] = ""
os.environ["ORT_DISABLE_ALL_ACCELERATORS"] = "1"
os.environ.setdefault("OMP_NUM_THREADS", "4")

import contextlib
import hashlib
import json
import math
import re
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

# Optional lightweight imaging / math dependencies.
try:
    from PIL import Image
except ImportError:  # pragma: no cover
    Image = None  # type: ignore[assignment]

try:
    import numpy as np
except ImportError:  # pragma: no cover
    np = None  # type: ignore[assignment]

SERVER_NAME = "tau-image-verifier"
SERVER_VERSION = "0.1.0"
PROTOCOL_VERSION = "2024-11-05"

DEFAULT_DETECT_MODELS_DIR = os.environ.get(
    "TAU_DETECT_MODELS_DIR",
    "/home/vsidot/probe/imagine-agent/models/detect",
)

YOLO_WEIGHT_MAP: dict[str, str] = {
    "face": "face_yolov8n.pt",
    "hand": "hand_yolov8n.pt",
    "person": "person_yolov8n-seg.pt",
}

WATERMARK_KEYWORDS: tuple[str, ...] = (
    "shutterstock",
    "gettyimages",
    "getty images",
    "alamy",
    "istock",
    "istockphoto",
    "dreamstime",
    "123rf",
    "depositphotos",
    "adobe stock",
    "adobestock",
    "vecteezy",
    "watermark",
    "preview only",
)

SERVER_INSTRUCTIONS = (
    "CPU-only (0 MiB VRAM) System-1 Image Decision & Verifier sidecar. "
    "Use verify_ocr for rendered text and Ideogram bbox IoU checks, "
    "detect_regions for 0-1000 normalized face/hand/person boxes & auto-crops, "
    "score_candidates for Best-of-N ranking with reference drift & diversity repulsion, "
    "and scrub_web_refs to filter SearXNG web image candidates."
)


# ---------------------------------------------------------------------------
# Geometry, text, and vector math helpers
# ---------------------------------------------------------------------------


def clamp_int(val: float, lo: int = 0, hi: int = 1000) -> int:
    """Clamps a float to [lo, hi] and rounds to int."""
    if math.isnan(val) or math.isinf(val):
        return lo
    return max(lo, min(hi, int(round(val))))


def to_norm_bbox(
    x0: float,
    y0: float,
    x1: float,
    y1: float,
    width: int,
    height: int,
) -> list[int]:
    """Converts pixel (x0, y0, x1, y1) to normalized 0-1000 [y0, x0, y1, x1]."""
    if width <= 0 or height <= 0:
        return [0, 0, 0, 0]
    ny0 = clamp_int((min(y0, y1) / height) * 1000.0)
    nx0 = clamp_int((min(x0, x1) / width) * 1000.0)
    ny1 = clamp_int((max(y0, y1) / height) * 1000.0)
    nx1 = clamp_int((max(x0, x1) / width) * 1000.0)
    return [ny0, nx0, ny1, nx1]


def bbox_area(box: list[int] | tuple[int, int, int, int]) -> int:
    """Area of a [y0, x0, y1, x1] box."""
    y0, x0, y1, x1 = box
    return max(0, y1 - y0) * max(0, x1 - x0)


def bbox_iou(
    box_a: list[int] | tuple[int, int, int, int],
    box_b: list[int] | tuple[int, int, int, int],
) -> float:
    """Computes IoU for two [y0, x0, y1, x1] boxes."""
    ay0, ax0, ay1, ax1 = box_a
    by0, bx0, by1, bx1 = box_b
    iy0 = max(ay0, by0)
    ix0 = max(ax0, bx0)
    iy1 = min(ay1, by1)
    ix1 = min(ax1, bx1)
    inter = max(0, iy1 - iy0) * max(0, ix1 - ix0)
    if inter <= 0:
        return 0.0
    union = bbox_area(box_a) + bbox_area(box_b) - inter
    if union <= 0:
        return 0.0
    return inter / union


def normalize_text(text: str) -> str:
    """Lowercases and collapses whitespace for robust OCR comparison."""
    return re.sub(r"\s+", " ", text.strip().lower())


def levenshtein_distance(a: str, b: str) -> int:
    """Standard O(min(m, n)) space Levenshtein edit distance."""
    if a == b:
        return 0
    if len(a) < len(b):
        a, b = b, a
    if not b:
        return len(a)
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, start=1):
        curr = [i]
        for j, cb in enumerate(b, start=1):
            cost = 0 if ca == cb else 1
            curr.append(min(curr[j - 1] + 1, prev[j] + 1, prev[j - 1] + cost))
        prev = curr
    return prev[-1]


def text_similarity(expected: str, detected: str) -> tuple[int, float]:
    """Returns (edit_distance, normalized_similarity in [0, 1]) on normalized strings."""
    na = normalize_text(expected)
    nb = normalize_text(detected)
    dist = levenshtein_distance(na, nb)
    denom = max(len(na), len(nb))
    if denom == 0:
        return 0, 1.0
    return dist, max(0.0, 1.0 - (dist / denom))


def l2_normalize(vec: list[float]) -> list[float]:
    """Returns a unit-norm copy of vec (or zeros if norm == 0)."""
    norm = math.sqrt(sum(v * v for v in vec))
    if norm <= 1e-12:
        return [0.0 for _ in vec]
    inv = 1.0 / norm
    return [v * inv for v in vec]


def cosine_similarity(a: list[float], b: list[float]) -> float:
    """Cosine similarity in [-1, 1] between two equal-length vectors."""
    if not a or not b or len(a) != len(b):
        return 0.0
    dot = sum(x * y for x, y in zip(a, b))
    na = math.sqrt(sum(x * x for x in a))
    nb = math.sqrt(sum(y * y for y in b))
    if na <= 1e-12 or nb <= 1e-12:
        return 0.0
    return max(-1.0, min(1.0, dot / (na * nb)))


def cosine_distance(a: list[float], b: list[float]) -> float:
    """Cosine distance = 1.0 - cosine_similarity, clamped to [0, 2]."""
    return max(0.0, 1.0 - cosine_similarity(a, b))


def get_image_size(image_path: str) -> tuple[int, int]:
    """Returns (width, height) of an image using PIL, or (0, 0) on failure."""
    if Image is None:
        return (0, 0)
    with Image.open(image_path) as img:
        return int(img.width), int(img.height)


# ---------------------------------------------------------------------------
# Lazy CPU Backend Registry (silencing stdout so JSON-RPC stays clean)
# ---------------------------------------------------------------------------


class _BackendRegistry:
    """Lazily initializes optional CPU ML backends on first use."""

    def __init__(self) -> None:
        self._ocr_loaded = False
        self._ocr_engine: Any = None
        self._ocr_backend: str = "fallback_none"

        self._yolo_available: bool | None = None
        self._yolo_cls: Any = None
        self._yolo_models: dict[str, Any] = {}

        self._clip_loaded = False
        self._clip_model: Any = None
        self._clip_preprocess: Any = None
        self._clip_tokenizer: Any = None
        self._clip_backend: str = "fallback_perceptual"

        self._dino_loaded = False
        self._dino_model: Any = None
        self._dino_transform: Any = None
        self._dino_backend: str = "fallback_perceptual"

    def get_ocr(self) -> tuple[Any, str]:
        if self._ocr_loaded:
            return self._ocr_engine, self._ocr_backend
        self._ocr_loaded = True
        with contextlib.redirect_stdout(sys.stderr):
            try:
                from rapidocr_onnxruntime import RapidOCR  # type: ignore[import-not-found]

                self._ocr_engine = RapidOCR()
                self._ocr_backend = "rapidocr_onnxruntime"
                return self._ocr_engine, self._ocr_backend
            except Exception:
                pass
            try:
                from rapidocr import RapidOCR  # type: ignore[import-not-found]

                self._ocr_engine = RapidOCR()
                self._ocr_backend = "rapidocr"
                return self._ocr_engine, self._ocr_backend
            except Exception:
                pass
        self._ocr_engine = None
        self._ocr_backend = "fallback_none"
        return None, self._ocr_backend

    def get_yolo(self, weight_path: str) -> tuple[Any, str | None]:
        if self._yolo_available is None:
            with contextlib.redirect_stdout(sys.stderr):
                try:
                    from ultralytics import YOLO  # type: ignore[import-not-found]

                    self._yolo_cls = YOLO
                    self._yolo_available = True
                except Exception:
                    self._yolo_available = False
        if not self._yolo_available or self._yolo_cls is None:
            return None, "ultralytics not installed"
        if not os.path.isfile(weight_path):
            return None, f"weight not found: {weight_path}"
        if weight_path not in self._yolo_models:
            with contextlib.redirect_stdout(sys.stderr):
                self._yolo_models[weight_path] = self._yolo_cls(weight_path)
        return self._yolo_models[weight_path], None

    def get_clip(self) -> tuple[Any, Any, Any, str]:
        if self._clip_loaded:
            return (
                self._clip_model,
                self._clip_preprocess,
                self._clip_tokenizer,
                self._clip_backend,
            )
        self._clip_loaded = True
        if os.environ.get("TAU_FORCE_FALLBACK", "") == "1":
            return None, None, None, self._clip_backend
        with contextlib.redirect_stdout(sys.stderr):
            try:
                import open_clip  # type: ignore[import-not-found]
                import torch  # type: ignore[import-not-found]

                model_name = os.environ.get("TAU_SIGLIP_MODEL", "ViT-B-16-SigLIP2")
                pretrained = os.environ.get("TAU_SIGLIP_PRETRAINED", "webli")
                model, _, preprocess = open_clip.create_model_and_transforms(
                    model_name, pretrained=pretrained, device="cpu"
                )
                model.eval()
                tokenizer = open_clip.get_tokenizer(model_name)
                self._clip_model = (model, torch)
                self._clip_preprocess = preprocess
                self._clip_tokenizer = tokenizer
                self._clip_backend = f"open_clip:{model_name}"
            except Exception:
                self._clip_model = None
                self._clip_backend = "fallback_perceptual"
        return (
            self._clip_model,
            self._clip_preprocess,
            self._clip_tokenizer,
            self._clip_backend,
        )

    def get_dino(self) -> tuple[Any, Any, str]:
        if self._dino_loaded:
            return self._dino_model, self._dino_transform, self._dino_backend
        self._dino_loaded = True
        if os.environ.get("TAU_FORCE_FALLBACK", "") == "1":
            return None, None, self._dino_backend
        with contextlib.redirect_stdout(sys.stderr):
            try:
                import timm  # type: ignore[import-not-found]
                import torch  # type: ignore[import-not-found]

                model_name = os.environ.get(
                    "TAU_DINO_MODEL", "vit_small_patch14_dinov2.lvd142m"
                )
                model = timm.create_model(model_name, pretrained=True, num_classes=0)
                model.eval()
                data_cfg = timm.data.resolve_model_data_config(model)
                transform = timm.data.create_transform(**data_cfg, is_training=False)
                self._dino_model = (model, torch)
                self._dino_transform = transform
                self._dino_backend = f"timm:{model_name}"
            except Exception:
                self._dino_model = None
                self._dino_backend = "fallback_perceptual"
        return self._dino_model, self._dino_transform, self._dino_backend


BACKENDS = _BackendRegistry()


# ---------------------------------------------------------------------------
# Tool 1: verify_ocr
# ---------------------------------------------------------------------------


def _parse_ideogram_text_elements(ideogram_json: Any) -> list[dict[str, Any]]:
    """Extracts planned text elements ({text, bbox?}) from an Ideogram JSON layout."""
    if ideogram_json is None:
        return []
    if isinstance(ideogram_json, str):
        ideogram_json = json.loads(ideogram_json)

    if isinstance(ideogram_json, list):
        raw_items = ideogram_json
    elif isinstance(ideogram_json, dict):
        raw_items = (
            ideogram_json.get("elements")
            or ideogram_json.get("objects")
            or ideogram_json.get("text_elements")
            or ideogram_json.get("regions")
            or []
        )
    else:
        return []

    parsed: list[dict[str, Any]] = []
    for item in raw_items:
        if not isinstance(item, dict):
            continue
        el_type = str(item.get("type", "")).lower()
        if el_type and el_type not in ("text", "typography", "label", "title"):
            continue
        text_val = (
            item.get("content")
            or item.get("text")
            or item.get("value")
            or item.get("label")
        )
        if not isinstance(text_val, str) or not text_val.strip():
            continue
        bbox_raw = item.get("bbox") or item.get("box") or item.get("rect")
        bbox: list[int] | None = None
        if isinstance(bbox_raw, (list, tuple)) and len(bbox_raw) == 4:
            bbox = [clamp_int(float(v)) for v in bbox_raw]
        parsed.append({"text": text_val, "bbox": bbox})
    return parsed


def _run_ocr_backend(image_path: str) -> tuple[list[dict[str, Any]], tuple[int, int], str]:
    """Runs RapidOCR on CPU if installed, returning (detections, (w, h), backend_name)."""
    width, height = get_image_size(image_path)
    engine, backend = BACKENDS.get_ocr()
    if engine is None:
        return [], (width, height), backend

    detections: list[dict[str, Any]] = []
    with contextlib.redirect_stdout(sys.stderr):
        raw_out = engine(image_path)

    # rapidocr_onnxruntime returns (result_list, elapse); rapidocr v2+ may return an object.
    items: Any = None
    if isinstance(raw_out, tuple) and len(raw_out) >= 1:
        items = raw_out[0]
    elif hasattr(raw_out, "boxes") and hasattr(raw_out, "txts"):
        boxes = raw_out.boxes or []
        txts = raw_out.txts or []
        scores = getattr(raw_out, "scores", None) or [1.0] * len(txts)
        items = list(zip(boxes, txts, scores))
    elif isinstance(raw_out, list):
        items = raw_out

    if items:
        for entry in items:
            if not isinstance(entry, (list, tuple)) or len(entry) < 2:
                continue
            poly = entry[0]
            txt = str(entry[1])
            conf = float(entry[2]) if len(entry) >= 3 and entry[2] is not None else 1.0
            xs = [float(pt[0]) for pt in poly]
            ys = [float(pt[1]) for pt in poly]
            box = to_norm_bbox(min(xs), min(ys), max(xs), max(ys), width, height)
            detections.append(
                {
                    "text": txt,
                    "confidence": round(conf, 4),
                    "bbox": box,
                }
            )
    return detections, (width, height), backend


def evaluate_ocr_results(
    detections: list[dict[str, Any]],
    expected_texts: list[str] | None = None,
    ideogram_json: Any = None,
) -> dict[str, Any]:
    """Evaluates OCR detections against expected_texts, ideogram_json, and watermark heuristics."""
    expected_checks: list[dict[str, Any]] = []
    for exp in expected_texts or []:
        best_det: dict[str, Any] | None = None
        best_dist = len(normalize_text(exp))
        best_sim = 0.0
        for det in detections:
            dist, sim = text_similarity(exp, str(det.get("text", "")))
            if best_det is None or sim > best_sim or (sim == best_sim and dist < best_dist):
                best_det = det
                best_dist = dist
                best_sim = sim
        matched_text = str(best_det.get("text", "")) if best_det else ""
        expected_checks.append(
            {
                "expected": exp,
                "matched_text": matched_text,
                "exact_match": matched_text == exp,
                "normalized_exact_match": normalize_text(matched_text) == normalize_text(exp),
                "edit_distance": best_dist,
                "similarity": round(best_sim, 4),
                "bbox": best_det.get("bbox") if best_det else None,
            }
        )

    ideogram_elements = _parse_ideogram_text_elements(ideogram_json)
    ideogram_checks: list[dict[str, Any]] = []
    for elem in ideogram_elements:
        planned_text = elem["text"]
        planned_bbox = elem["bbox"]
        best_det = None
        best_combined = -1.0
        best_dist = len(normalize_text(planned_text))
        best_sim = 0.0
        best_iou = 0.0
        for det in detections:
            det_text = str(det.get("text", ""))
            det_bbox = det.get("bbox")
            dist, sim = text_similarity(planned_text, det_text)
            iou = (
                bbox_iou(planned_bbox, det_bbox)
                if (planned_bbox is not None and isinstance(det_bbox, list) and len(det_bbox) == 4)
                else 0.0
            )
            combined = (0.5 * sim + 0.5 * iou) if planned_bbox is not None else sim
            if combined > best_combined:
                best_combined = combined
                best_det = det
                best_dist = dist
                best_sim = sim
                best_iou = iou
        det_text = str(best_det.get("text", "")) if best_det else ""
        det_bbox = best_det.get("bbox") if best_det else None
        passed = best_sim >= 0.85 and (planned_bbox is None or best_iou >= 0.35)
        ideogram_checks.append(
            {
                "planned_text": planned_text,
                "planned_bbox": planned_bbox,
                "detected_text": det_text,
                "detected_bbox": det_bbox,
                "exact_match": det_text == planned_text,
                "normalized_exact_match": normalize_text(det_text) == normalize_text(planned_text),
                "edit_distance": best_dist,
                "similarity": round(best_sim, 4),
                "iou": round(best_iou, 4) if planned_bbox is not None else None,
                "passed": passed,
            }
        )

    # Watermark / text-clutter heuristics.
    full_text_norm = normalize_text(" ".join(str(d.get("text", "")) for d in detections))
    watermark_hits = [kw for kw in WATERMARK_KEYWORDS if kw in full_text_norm]
    total_text_area = sum(
        bbox_area(d["bbox"])
        for d in detections
        if isinstance(d.get("bbox"), list) and len(d["bbox"]) == 4
    )
    text_area_ratio = min(1.0, total_text_area / 1_000_000.0)
    clutter_flag = len(detections) >= 12 or text_area_ratio > 0.25
    watermark_or_clutter = bool(watermark_hits) or clutter_flag

    sims = [c["similarity"] for c in expected_checks] + [c["similarity"] for c in ideogram_checks]
    ious = [c["iou"] for c in ideogram_checks if c["iou"] is not None]
    all_exact = (
        all(c["normalized_exact_match"] for c in expected_checks)
        and all(c["normalized_exact_match"] for c in ideogram_checks)
        if (expected_checks or ideogram_checks)
        else None
    )

    return {
        "detections": detections,
        "detection_count": len(detections),
        "expected_checks": expected_checks,
        "ideogram_checks": ideogram_checks,
        "mean_similarity": round(sum(sims) / len(sims), 4) if sims else None,
        "mean_iou": round(sum(ious) / len(ious), 4) if ious else None,
        "all_exact_match": all_exact,
        "watermark_or_clutter": watermark_or_clutter,
        "watermark_hits": watermark_hits,
        "text_area_ratio": round(text_area_ratio, 4),
    }


def tool_verify_ocr(
    image_path: str,
    expected_texts: list[str] | None = None,
    ideogram_json: Any = None,
) -> dict[str, Any]:
    """MCP tool implementation for `verify_ocr`."""
    t0 = time.perf_counter()
    if not image_path or not os.path.isfile(image_path):
        return {"ok": False, "error": f"image not found: {image_path}"}

    detections, (width, height), backend = _run_ocr_backend(image_path)
    report = evaluate_ocr_results(
        detections=detections,
        expected_texts=expected_texts,
        ideogram_json=ideogram_json,
    )
    report["ok"] = True
    report["image_path"] = image_path
    report["image_size"] = [width, height]
    report["backend"] = backend
    if backend == "fallback_none":
        report["fallback_warning"] = (
            "rapidocr_onnxruntime is not installed; returning empty OCR detections."
        )
    report["elapsed_ms"] = round((time.perf_counter() - t0) * 1000.0, 2)
    return report


# ---------------------------------------------------------------------------
# Tool 2: detect_regions
# ---------------------------------------------------------------------------


def _save_auto_crop(
    image_path: str,
    norm_bbox: list[int],
    label: str,
    index: int,
    crop_dir: str,
    pad_frac: float = 0.10,
) -> str | None:
    """Saves a padded PNG crop of norm_bbox ([y0, x0, y1, x1] in 0-1000)."""
    if Image is None:
        return None
    os.makedirs(crop_dir, exist_ok=True)
    with Image.open(image_path) as img:
        w, h = img.width, img.height
        ny0, nx0, ny1, nx1 = norm_bbox
        py0 = (ny0 / 1000.0) * h
        px0 = (nx0 / 1000.0) * w
        py1 = (ny1 / 1000.0) * h
        px1 = (nx1 / 1000.0) * w
        bw = max(1.0, px1 - px0)
        bh = max(1.0, py1 - py0)
        cx0 = max(0, int(math.floor(px0 - bw * pad_frac)))
        cy0 = max(0, int(math.floor(py0 - bh * pad_frac)))
        cx1 = min(w, int(math.ceil(px1 + bw * pad_frac)))
        cy1 = min(h, int(math.ceil(py1 + bh * pad_frac)))
        if cx1 <= cx0 or cy1 <= cy0:
            return None
        stem = Path(image_path).stem
        out_path = os.path.join(crop_dir, f"{stem}_{label}_{index}.png")
        img.crop((cx0, cy0, cx1, cy1)).save(out_path, format="PNG")
        return out_path


def tool_detect_regions(
    image_path: str,
    queries: list[str] | None = None,
    max_results: int = 6,
    auto_crop: bool = False,
    crop_dir: str | None = None,
    models_dir: str | None = None,
    private: bool = False,
) -> dict[str, Any]:
    """MCP tool implementation for `detect_regions`."""
    t0 = time.perf_counter()
    if not image_path or not os.path.isfile(image_path):
        return {"ok": False, "error": f"image not found: {image_path}"}

    query_list = [q.strip().lower() for q in (queries or ["face", "hand", "person"]) if q.strip()]
    max_results = max(1, int(max_results))
    weights_root = models_dir or DEFAULT_DETECT_MODELS_DIR
    width, height = get_image_size(image_path)

    detections: list[dict[str, Any]] = []
    missing_weights: list[str] = []
    warnings: list[str] = []
    used_yolo = False

    for q in query_list:
        weight_name = YOLO_WEIGHT_MAP.get(q)
        if not weight_name:
            warnings.append(f"unsupported query '{q}' (supported: {sorted(YOLO_WEIGHT_MAP)})")
            continue
        weight_path = os.path.join(weights_root, weight_name)
        model, err = BACKENDS.get_yolo(weight_path)
        if model is None:
            if err and "weight not found" in err:
                missing_weights.append(weight_path)
            elif err and err not in warnings:
                warnings.append(err)
            continue

        used_yolo = True
        with contextlib.redirect_stdout(sys.stderr):
            results = model.predict(source=image_path, device="cpu", verbose=False)
        for r in results:
            boxes = getattr(r, "boxes", None)
            if boxes is None:
                continue
            xyxy_list = boxes.xyxy.tolist()
            conf_list = boxes.conf.tolist()
            for coords, conf in zip(xyxy_list, conf_list):
                x0, y0, x1, y1 = [float(c) for c in coords[:4]]
                norm_box = to_norm_bbox(x0, y0, x1, y1, width, height)
                detections.append(
                    {
                        "label": q,
                        "confidence": round(float(conf), 4),
                        "bbox": norm_box,
                    }
                )

    detections.sort(key=lambda d: d["confidence"], reverse=True)
    detections = detections[:max_results]

    counts: dict[str, int] = {q: 0 for q in query_list}
    for det in detections:
        lbl = det["label"]
        counts[lbl] = counts.get(lbl, 0) + 1

    if auto_crop and detections and not private and os.environ.get("TAU_PRIVATE_SESSION") != "1":
        target_dir = crop_dir or os.path.join(tempfile.gettempdir(), "tau_image_verifier_crops")
        for idx, det in enumerate(detections):
            crop_path = _save_auto_crop(
                image_path=image_path,
                norm_bbox=det["bbox"],
                label=det["label"],
                index=idx,
                crop_dir=target_dir,
            )
            if crop_path:
                det["crop_path"] = crop_path

    out: dict[str, Any] = {
        "ok": True,
        "image_path": image_path,
        "image_size": [width, height],
        "queries": query_list,
        "detections": detections,
        "counts": counts,
        "backend": "yolov8n_cpu" if used_yolo else "fallback_none",
        "missing_weights": missing_weights,
        "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 2),
    }
    if warnings:
        out["warnings"] = warnings
    return out


# ---------------------------------------------------------------------------
# Tool 3: score_candidates (SigLIP 2 / OpenCLIP + DINOv2 + Diversity Guard)
# ---------------------------------------------------------------------------


def _perceptual_image_embedding(image_path: str) -> list[float]:
    """Deterministic CPU perceptual embedding (smooth spatial RGB + color moments + edges)."""
    if Image is not None and np is not None:
        with Image.open(image_path) as img:
            rgb = img.convert("RGB").resize((32, 32), Image.Resampling.BILINEAR)
            arr = np.asarray(rgb, dtype=np.float32) / 255.0  # (32, 32, 3)

        # 8x8 spatial average RGB -> 192 dims (smooth to small color shifts)
        grid = arr.reshape(8, 4, 8, 4, 3).mean(axis=(1, 3)).reshape(-1)
        # Global per-channel mean & std -> 6 dims
        means = arr.mean(axis=(0, 1))
        stds = arr.std(axis=(0, 1))
        # Grayscale gradient energy on 4x4 grid -> 16 dims
        gray = 0.299 * arr[:, :, 0] + 0.587 * arr[:, :, 1] + 0.114 * arr[:, :, 2]
        gx = np.abs(np.diff(gray, axis=1, append=gray[:, -1:]))
        gy = np.abs(np.diff(gray, axis=0, append=gray[-1:, :]))
        grad = np.sqrt(gx * gx + gy * gy).reshape(4, 8, 4, 8).mean(axis=(1, 3)).reshape(-1)

        vec = np.concatenate([grid, means, stds, grad * 2.0]).tolist()
        return l2_normalize([float(x) for x in vec])

    # Pure-Python byte-histogram fallback when PIL/numpy are unavailable.
    data = Path(image_path).read_bytes()
    bins = [0.0] * 64
    for b in data:
        bins[b >> 2] += 1.0
    return l2_normalize(bins)


def _fallback_prompt_alignment(image_path: str, prompt: str, img_emb: list[float]) -> float:
    """Deterministic fallback prompt-image score in [0, 1] when OpenCLIP is unavailable."""
    # Combine filename token overlap (helpful in tests/web refs) with deterministic hash-proj.
    tokens = set(re.findall(r"[a-z0-9]+", normalize_text(prompt)))
    name_tokens = set(re.findall(r"[a-z0-9]+", normalize_text(Path(image_path).stem)))
    overlap = (len(tokens & name_tokens) / len(tokens)) if tokens else 0.0

    # Project prompt hash into embedding dimension for deterministic tie-breaking.
    digest = hashlib.sha256(normalize_text(prompt).encode("utf-8")).digest()
    proj = [((digest[i % len(digest)] / 255.0) * 2.0 - 1.0) for i in range(len(img_emb))]
    sim = 0.5 * (cosine_similarity(img_emb, l2_normalize(proj)) + 1.0)
    return round(min(1.0, max(0.0, 0.7 * overlap + 0.3 * sim)), 4)


def _compute_clip_scores(image_paths: list[str], prompt: str) -> tuple[list[float], str]:
    """Computes prompt-image alignment scores via SigLIP2/OpenCLIP on CPU or fallback."""
    clip_pack, preprocess, tokenizer, backend = BACKENDS.get_clip()
    if clip_pack is not None and Image is not None:
        model, torch = clip_pack
        imgs = []
        for p in image_paths:
            with Image.open(p) as im:
                imgs.append(preprocess(im.convert("RGB")))
        img_tensor = torch.stack(imgs, dim=0)
        text_tokens = tokenizer([prompt])
        with torch.no_grad():
            img_feat = model.encode_image(img_tensor)
            txt_feat = model.encode_text(text_tokens)
            img_feat = img_feat / img_feat.norm(dim=-1, keepdim=True)
            txt_feat = txt_feat / txt_feat.norm(dim=-1, keepdim=True)
            sims = (img_feat @ txt_feat.T).squeeze(-1).tolist()
        if isinstance(sims, float):
            sims = [sims]
        return [round(float(s), 4) for s in sims], backend

    embs = [_perceptual_image_embedding(p) for p in image_paths]
    scores = [_fallback_prompt_alignment(p, prompt, e) for p, e in zip(image_paths, embs)]
    return scores, "fallback_perceptual"


def _compute_dino_embeddings(image_paths: list[str]) -> tuple[list[list[float]], str]:
    """Computes DINOv2 embeddings on CPU or deterministic perceptual fallback."""
    dino_pack, transform, backend = BACKENDS.get_dino()
    if dino_pack is not None and Image is not None:
        model, torch = dino_pack
        imgs = []
        for p in image_paths:
            with Image.open(p) as im:
                imgs.append(transform(im.convert("RGB")))
        batch = torch.stack(imgs, dim=0)
        with torch.no_grad():
            feats = model(batch)
            feats = feats / feats.norm(dim=-1, keepdim=True)
            vecs = feats.tolist()
        return [[float(x) for x in v] for v in vecs], backend

    return [_perceptual_image_embedding(p) for p in image_paths], "fallback_perceptual"


def rank_candidates_from_features(
    image_paths: list[str],
    prompt_scores: list[float],
    candidate_embeddings: list[list[float]],
    ref_paths: list[str] | None = None,
    ref_embeddings: list[list[float]] | None = None,
    top_k: int = 2,
    min_diversity_dist: float = 0.08,
    drift_threshold: float = 0.35,
) -> dict[str, Any]:
    """Pure ranking, reference-drift, and diversity-repulsion math (unit-testable directly)."""
    top_k = max(1, int(top_k))
    min_diversity_dist = max(0.0, float(min_diversity_dist))
    refs = ref_paths or []
    ref_embs = ref_embeddings or []

    entries: list[dict[str, Any]] = []
    for idx, (path, p_score, emb) in enumerate(
        zip(image_paths, prompt_scores, candidate_embeddings)
    ):
        ref_sims: dict[str, float] = {}
        for r_path, r_emb in zip(refs, ref_embs):
            ref_sims[r_path] = round(cosine_similarity(emb, r_emb), 4)

        if ref_sims:
            max_ref_sim = max(ref_sims.values())
            mean_ref_sim = sum(ref_sims.values()) / len(ref_sims)
            drift_score = max(0.0, 1.0 - max_ref_sim)
            # Capped ref-consistency bonus (0.35 weight) so prompt adherence still dominates.
            composite = 0.65 * float(p_score) + 0.35 * max(0.0, max_ref_sim)
        else:
            max_ref_sim = None
            mean_ref_sim = None
            drift_score = None
            composite = float(p_score)

        entries.append(
            {
                "index": idx,
                "image_path": path,
                "prompt_score": round(float(p_score), 4),
                "composite_score": round(composite, 4),
                "ref_similarities": ref_sims,
                "max_ref_similarity": round(max_ref_sim, 4) if max_ref_sim is not None else None,
                "mean_ref_similarity": round(mean_ref_sim, 4) if mean_ref_sim is not None else None,
                "drift_score": round(drift_score, 4) if drift_score is not None else None,
                "drift_warning": (drift_score > drift_threshold) if drift_score is not None else False,
                "_emb": emb,
            }
        )

    entries.sort(key=lambda e: (-e["composite_score"], e["index"]))

    selected: list[dict[str, Any]] = []
    pruned_duplicates: list[dict[str, Any]] = []

    for rank_idx, entry in enumerate(entries, start=1):
        entry["rank"] = rank_idx
        if len(selected) >= top_k:
            entry["selected"] = False
            entry["selection_reason"] = "below_top_k"
            continue

        if not selected:
            entry["selected"] = True
            entry["selection_reason"] = "top_ranked"
            entry["min_dist_to_selected"] = None
            selected.append(entry)
            continue

        dists = [
            (cosine_distance(entry["_emb"], sel["_emb"]), sel["image_path"])
            for sel in selected
        ]
        min_dist, closest_path = min(dists, key=lambda x: x[0])
        entry["min_dist_to_selected"] = round(min_dist, 4)
        entry["closest_selected"] = closest_path

        if min_dist >= min_diversity_dist:
            entry["selected"] = True
            entry["selection_reason"] = "diverse_survivor"
            selected.append(entry)
        else:
            entry["selected"] = False
            entry["selection_reason"] = "pruned_diversity_duplicate"
            pruned_duplicates.append(
                {
                    "image_path": entry["image_path"],
                    "min_dist_to_selected": round(min_dist, 4),
                    "closest_selected": closest_path,
                }
            )

    # Compute min pairwise distance among selected survivors.
    selected_min_pairwise: float | None = None
    if len(selected) >= 2:
        pair_dists = []
        for i in range(len(selected)):
            for j in range(i + 1, len(selected)):
                pair_dists.append(cosine_distance(selected[i]["_emb"], selected[j]["_emb"]))
        selected_min_pairwise = round(min(pair_dists), 4)

    # Strip internal _emb before returning JSON.
    clean_ranked = [{k: v for k, v in e.items() if k != "_emb"} for e in entries]
    clean_selected = [e for e in clean_ranked if e["selected"]]

    return {
        "selected": clean_selected,
        "ranked": clean_ranked,
        "pruned_duplicates": pruned_duplicates,
        "selected_min_pairwise_dist": selected_min_pairwise,
        "min_diversity_dist": min_diversity_dist,
        "top_k": top_k,
    }


def tool_score_candidates(
    image_paths: list[str],
    prompt: str,
    ref_paths: list[str] | None = None,
    top_k: int = 2,
    min_diversity_dist: float = 0.08,
) -> dict[str, Any]:
    """MCP tool implementation for `score_candidates`."""
    t0 = time.perf_counter()
    if not image_paths:
        return {"ok": False, "error": "image_paths must be a non-empty list"}
    missing = [p for p in image_paths if not os.path.isfile(p)]
    if missing:
        return {"ok": False, "error": f"candidate image(s) not found: {missing}"}

    refs = list(ref_paths or [])
    missing_refs = [p for p in refs if not os.path.isfile(p)]
    if missing_refs:
        return {"ok": False, "error": f"reference image(s) not found: {missing_refs}"}

    prompt_scores, clip_backend = _compute_clip_scores(image_paths, prompt)
    all_paths = list(image_paths) + refs
    all_embs, dino_backend = _compute_dino_embeddings(all_paths)
    cand_embs = all_embs[: len(image_paths)]
    ref_embs = all_embs[len(image_paths) :]

    res = rank_candidates_from_features(
        image_paths=image_paths,
        prompt_scores=prompt_scores,
        candidate_embeddings=cand_embs,
        ref_paths=refs,
        ref_embeddings=ref_embs,
        top_k=top_k,
        min_diversity_dist=min_diversity_dist,
    )
    res["ok"] = True
    res["prompt"] = prompt
    res["backends"] = {"alignment": clip_backend, "embedding": dino_backend}
    res["elapsed_ms"] = round((time.perf_counter() - t0) * 1000.0, 2)
    return res


# ---------------------------------------------------------------------------
# Tool 4: scrub_web_refs
# ---------------------------------------------------------------------------


def _url_or_title_watermark_hits(url: str, title: str) -> list[str]:
    haystack = normalize_text(f"{url} {title}")
    return [kw for kw in WATERMARK_KEYWORDS if kw in haystack]


def tool_scrub_web_refs(
    candidates: list[Any],
    query: str,
    min_side: int = 384,
    max_keep: int = 3,
    max_aspect_ratio: float = 3.5,
    max_text_area_ratio: float = 0.15,
) -> dict[str, Any]:
    """MCP tool implementation for `scrub_web_refs`."""
    t0 = time.perf_counter()
    if not isinstance(candidates, list):
        return {"ok": False, "error": "candidates must be a list"}

    min_side = max(1, int(min_side))
    max_keep = max(1, int(max_keep))
    max_aspect_ratio = max(1.0, float(max_aspect_ratio))
    max_text_area_ratio = max(0.0, float(max_text_area_ratio))

    survivors: list[dict[str, Any]] = []
    rejected: list[dict[str, Any]] = []
    ocr_backend_used = "not_run"

    for idx, raw in enumerate(candidates):
        if isinstance(raw, str):
            item: dict[str, Any] = {"image_path": raw}
        elif isinstance(raw, dict):
            item = dict(raw)
            if "image_path" not in item and "path" in item:
                item["image_path"] = item["path"]
        else:
            rejected.append({"index": idx, "reasons": ["invalid_candidate_entry"]})
            continue

        img_path = str(item.get("image_path") or "")
        url = str(item.get("url") or "")
        title = str(item.get("title") or "")
        reasons: list[str] = []

        # 1. URL / title stock-watermark check.
        meta_wm = _url_or_title_watermark_hits(url, title)
        if meta_wm:
            reasons.append(f"watermark_metadata:{','.join(meta_wm)}")

        # 2. Resolution & aspect ratio check.
        width = int(item.get("width") or 0)
        height = int(item.get("height") or 0)
        has_file = bool(img_path and os.path.isfile(img_path))
        if has_file:
            fw, fh = get_image_size(img_path)
            if fw > 0 and fh > 0:
                width, height = fw, fh
        elif img_path and (width <= 0 or height <= 0):
            reasons.append("file_not_found")

        if width <= 0 or height <= 0:
            reasons.append("unknown_dimensions")
        else:
            short_side = min(width, height)
            long_side = max(width, height)
            aspect = long_side / short_side
            if short_side < min_side:
                reasons.append(f"low_resolution:{width}x{height}<{min_side}")
            if aspect > max_aspect_ratio:
                reasons.append(f"extreme_aspect:{aspect:.2f}>{max_aspect_ratio:.2f}")

        # 3. OCR watermark / text-clutter check (or pre-supplied ocr_detections for testing).
        text_area_ratio = 0.0
        ocr_wm_hits: list[str] = []
        if not reasons:
            if isinstance(item.get("ocr_detections"), list):
                ocr_eval = evaluate_ocr_results(item["ocr_detections"])
                ocr_backend_used = "injected"
                text_area_ratio = float(ocr_eval["text_area_ratio"])
                ocr_wm_hits = list(ocr_eval["watermark_hits"])
                if ocr_eval["watermark_or_clutter"] or text_area_ratio > max_text_area_ratio:
                    reasons.append(
                        f"watermark_or_text_clutter:area={text_area_ratio:.3f},hits={ocr_wm_hits}"
                    )
            elif has_file:
                ocr_res = tool_verify_ocr(img_path)
                ocr_backend_used = str(ocr_res.get("backend", "fallback_none"))
                if ocr_res.get("ok"):
                    text_area_ratio = float(ocr_res.get("text_area_ratio", 0.0))
                    ocr_wm_hits = list(ocr_res.get("watermark_hits", []))
                    if ocr_res.get("watermark_or_clutter") or text_area_ratio > max_text_area_ratio:
                        reasons.append(
                            f"watermark_or_text_clutter:area={text_area_ratio:.3f},hits={ocr_wm_hits}"
                        )

        record = {
            "index": idx,
            "image_path": img_path or None,
            "url": url or None,
            "title": title or None,
            "width": width,
            "height": height,
            "text_area_ratio": round(text_area_ratio, 4),
            "_has_file": has_file,
        }
        if reasons:
            record["reasons"] = reasons
            rejected.append({k: v for k, v in record.items() if k != "_has_file"})
        else:
            survivors.append(record)

    # 4. Semantic relevance scoring against `query`.
    alignment_backend = "not_run"
    file_survivors = [s for s in survivors if s["_has_file"]]
    if file_survivors:
        scores, alignment_backend = _compute_clip_scores(
            [str(s["image_path"]) for s in file_survivors], query
        )
        for s, sc in zip(file_survivors, scores):
            s["query_similarity"] = round(float(sc), 4)

    for s in survivors:
        if "query_similarity" not in s:
            # Metadata-only candidate: token overlap against title/url.
            q_toks = set(re.findall(r"[a-z0-9]+", normalize_text(query)))
            m_toks = set(
                re.findall(r"[a-z0-9]+", normalize_text(f"{s.get('title') or ''} {s.get('url') or ''}"))
            )
            s["query_similarity"] = round((len(q_toks & m_toks) / len(q_toks)) if q_toks else 0.0, 4)

    survivors.sort(key=lambda s: (-s["query_similarity"], -(s["width"] * s["height"]), s["index"]))
    kept_raw = survivors[:max_keep]
    overflow = survivors[max_keep:]
    for ov in overflow:
        ov_clean = {k: v for k, v in ov.items() if k != "_has_file"}
        ov_clean["reasons"] = ["exceeded_max_keep"]
        rejected.append(ov_clean)

    kept = [{k: v for k, v in k_item.items() if k != "_has_file"} for k_item in kept_raw]

    return {
        "ok": True,
        "query": query,
        "kept": kept,
        "rejected": rejected,
        "total_in": len(candidates),
        "total_kept": len(kept),
        "backends": {"ocr": ocr_backend_used, "alignment": alignment_backend},
        "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 2),
    }


# ---------------------------------------------------------------------------
# MCP Tool Registry & JSON-RPC 2.0 Stdio Loop
# ---------------------------------------------------------------------------


TOOLS_SCHEMA: list[dict[str, Any]] = [
    {
        "name": "verify_ocr",
        "description": (
            "CPU-only (0 MiB VRAM) OCR verification via RapidOCR. Returns detected text strings "
            "with 0-1000 [y0,x0,y1,x1] bboxes, exact/edit-distance scores against expected_texts, "
            "Ideogram planned-vs-detected bbox IoU, and watermark/text-clutter flag."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "image_path": {"type": "string", "description": "Absolute path to image file."},
                "expected_texts": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Optional list of strings expected to appear in the image.",
                },
                "ideogram_json": {
                    "description": "Optional Ideogram 4.6 layout JSON (object or JSON string) with planned text elements and 0-1000 bboxes."
                },
            },
            "required": ["image_path"],
        },
    },
    {
        "name": "detect_regions",
        "description": (
            "CPU-only (0 MiB VRAM) YOLOv8n region/anatomy grounding for face, hand, and person. "
            "Returns 0-1000 [y0,x0,y1,x1] bboxes, counts, and optional padded auto-crop PNG paths."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "image_path": {"type": "string", "description": "Absolute path to image file."},
                "queries": {
                    "type": "array",
                    "items": {"type": "string"},
                    "default": ["face", "hand", "person"],
                    "description": "Region labels to detect (face, hand, person).",
                },
                "max_results": {
                    "type": "integer",
                    "default": 6,
                    "description": "Maximum number of detections returned.",
                },
                "auto_crop": {
                    "type": "boolean",
                    "default": False,
                    "description": "Save padded PNG crops for detected regions.",
                },
                "crop_dir": {
                    "type": "string",
                    "description": "Optional output directory for auto-crops.",
                },
            },
            "required": ["image_path"],
        },
    },
    {
        "name": "score_candidates",
        "description": (
            "CPU-only (0 MiB VRAM) Best-of-N candidate scorer using SigLIP 2 / OpenCLIP + DINOv2. "
            "Computes prompt alignment, reference/edit drift cosine similarity vs ref_paths, "
            "and enforces min_diversity_dist pairwise repulsion among top_k survivors."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "image_paths": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "List of candidate image paths to rank.",
                },
                "prompt": {"type": "string", "description": "Target text prompt."},
                "ref_paths": {
                    "type": "array",
                    "items": {"type": "string"},
                    "default": [],
                    "description": "Optional reference/source image paths for drift scoring.",
                },
                "top_k": {
                    "type": "integer",
                    "default": 2,
                    "description": "Number of diverse survivors to select.",
                },
                "min_diversity_dist": {
                    "type": "number",
                    "default": 0.08,
                    "description": "Minimum pairwise cosine distance between top_k survivors.",
                },
            },
            "required": ["image_paths", "prompt"],
        },
    },
    {
        "name": "scrub_web_refs",
        "description": (
            "CPU-only (0 MiB VRAM) filter for SearXNG web image candidates. Screens out low-res, "
            "extreme aspect ratio, and watermarked/text-cluttered images, then ranks by SigLIP 2 "
            "similarity to query."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "candidates": {
                    "type": "array",
                    "description": "List of image paths or candidate objects ({image_path, url?, width?, height?, title?}).",
                },
                "query": {"type": "string", "description": "Target entity/subject query."},
                "min_side": {
                    "type": "integer",
                    "default": 384,
                    "description": "Minimum allowed shorter image side in pixels.",
                },
                "max_keep": {
                    "type": "integer",
                    "default": 3,
                    "description": "Maximum number of passing candidates to keep.",
                },
            },
            "required": ["candidates", "query"],
        },
    },
]


def _dispatch_tool(name: str, arguments: dict[str, Any]) -> dict[str, Any]:
    if name == "verify_ocr":
        return tool_verify_ocr(
            image_path=str(arguments.get("image_path", "")),
            expected_texts=arguments.get("expected_texts"),
            ideogram_json=arguments.get("ideogram_json"),
        )
    if name == "detect_regions":
        return tool_detect_regions(
            image_path=str(arguments.get("image_path", "")),
            queries=arguments.get("queries"),
            max_results=int(arguments.get("max_results", 6)),
            auto_crop=bool(arguments.get("auto_crop", False)),
            crop_dir=arguments.get("crop_dir"),
            private=bool(arguments.get("private", False)),
        )
    if name == "score_candidates":
        return tool_score_candidates(
            image_paths=list(arguments.get("image_paths") or []),
            prompt=str(arguments.get("prompt", "")),
            ref_paths=list(arguments.get("ref_paths") or []),
            top_k=int(arguments.get("top_k", 2)),
            min_diversity_dist=float(arguments.get("min_diversity_dist", 0.08)),
        )
    if name == "scrub_web_refs":
        return tool_scrub_web_refs(
            candidates=list(arguments.get("candidates") or []),
            query=str(arguments.get("query", "")),
            min_side=int(arguments.get("min_side", 384)),
            max_keep=int(arguments.get("max_keep", 3)),
            max_aspect_ratio=float(arguments.get("max_aspect_ratio", 3.5)),
            max_text_area_ratio=float(arguments.get("max_text_area_ratio", 0.15)),
        )
    raise KeyError(f"unknown tool: {name}")


def handle_rpc_request(req: dict[str, Any]) -> dict[str, Any] | None:
    """Processes one JSON-RPC 2.0 request dict; returns response dict or None for notifications."""
    req_id = req.get("id")
    method = req.get("method")
    params = req.get("params") or {}

    # Notifications carry no id and expect no reply.
    if req_id is None:
        return None

    if method == "initialize":
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
                "instructions": SERVER_INSTRUCTIONS,
            },
        }

    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}

    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS_SCHEMA}}

    if method == "tools/call":
        if not isinstance(params, dict):
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": "Invalid params"},
            }
        tool_name = params.get("name")
        arguments = params.get("arguments") or {}
        if not isinstance(tool_name, str) or not isinstance(arguments, dict):
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": "Invalid tool call params"},
            }
        try:
            result = _dispatch_tool(tool_name, arguments)
        except KeyError as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": str(exc)},
            }
        except Exception as exc:
            result = {"ok": False, "error": f"{type(exc).__name__}: {exc}"}

        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "content": [{"type": "text", "text": json.dumps(result, separators=(",", ":"))}],
                "isError": not bool(result.get("ok", True)),
            },
        }

    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def serve_stdio() -> int:
    """Runs the line-delimited JSON-RPC 2.0 MCP server loop over stdin/stdout."""
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError as exc:
            resp = {
                "jsonrpc": "2.0",
                "id": None,
                "error": {"code": -32700, "message": f"Parse error: {exc}"},
            }
            sys.stdout.write(json.dumps(resp, separators=(",", ":")) + "\n")
            sys.stdout.flush()
            continue

        if not isinstance(req, dict):
            continue

        resp = handle_rpc_request(req)
        if resp is not None:
            sys.stdout.write(json.dumps(resp, separators=(",", ":")) + "\n")
            sys.stdout.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(serve_stdio())
