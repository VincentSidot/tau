#!/usr/bin/env python3
"""Unit & stdio integration tests for the tau#14 CPU Image Verifier MCP sidecar."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from PIL import Image, ImageDraw

# Ensure sibling server module is importable regardless of test runner cwd.
HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import server  # noqa: E402


def _make_pattern_png(path: Path, size: tuple[int, int], mode: str) -> str:
    """Creates deterministic synthetic PNG images with distinct visual signatures."""
    w, h = size
    img = Image.new("RGB", (w, h), (20, 20, 20))
    draw = ImageDraw.Draw(img)
    if mode == "red_circle":
        draw.rectangle([0, 0, w, h], fill=(30, 10, 10))
        draw.ellipse([w // 4, h // 4, 3 * w // 4, 3 * h // 4], fill=(230, 40, 40))
    elif mode == "red_circle_clone":
        draw.rectangle([0, 0, w, h], fill=(32, 10, 10))
        draw.ellipse([w // 4, h // 4, 3 * w // 4, 3 * h // 4], fill=(228, 42, 42))
    elif mode == "blue_stripes":
        draw.rectangle([0, 0, w, h], fill=(10, 25, 190))
        for y in range(0, h, max(8, h // 12)):
            draw.rectangle([0, y, w, y + max(3, h // 24)], fill=(200, 230, 255))
    elif mode == "green_checker":
        step = max(16, min(w, h) // 8)
        for y in range(0, h, step):
            for x in range(0, w, step):
                col = (30, 210, 80) if ((x // step + y // step) % 2 == 0) else (240, 240, 60)
                draw.rectangle([x, y, x + step, y + step], fill=col)
    else:
        draw.rectangle([0, 0, w, h], fill=(128, 128, 128))
    img.save(path, format="PNG")
    return str(path)


class TestGeometryAndTextHelpers(unittest.TestCase):
    def test_cuda_disabled_at_import(self) -> None:
        self.assertEqual(os.environ.get("CUDA_VISIBLE_DEVICES"), "")
        self.assertEqual(os.environ.get("ORT_DISABLE_ALL_ACCELERATORS"), "1")

    def test_to_norm_bbox_and_iou(self) -> None:
        box = server.to_norm_bbox(100, 50, 300, 250, width=400, height=500)
        self.assertEqual(box, [100, 250, 500, 750])
        self.assertAlmostEqual(server.bbox_iou(box, box), 1.0, places=6)
        self.assertAlmostEqual(server.bbox_iou([0, 0, 100, 100], [200, 200, 300, 300]), 0.0, places=6)
        # 50x100 overlap over (100x100 + 100x100 - 50x100) = 5000 / 15000 = 1/3
        self.assertAlmostEqual(
            server.bbox_iou([0, 0, 100, 100], [0, 50, 100, 150]),
            1.0 / 3.0,
            places=5,
        )

    def test_levenshtein_and_similarity(self) -> None:
        dist, sim = server.text_similarity("NEUTRINO 2026", "  neutrino   2026 ")
        self.assertEqual(dist, 0)
        self.assertEqual(sim, 1.0)
        dist2, sim2 = server.text_similarity("OPEN NOW", "OPN NOW")
        self.assertEqual(dist2, 1)
        self.assertAlmostEqual(sim2, 1.0 - 1.0 / 8.0, places=4)


class TestVerifyOcrLogic(unittest.TestCase):
    def test_ideogram_bbox_iou_and_edit_distance(self) -> None:
        detections = [
            {"text": "NEUTRINO", "confidence": 0.99, "bbox": [100, 200, 200, 800]},
            {"text": "OPEN SOURE", "confidence": 0.91, "bbox": [700, 250, 800, 750]},
        ]
        ideogram_layout = {
            "elements": [
                {"type": "background", "description": "dark studio"},
                {"type": "text", "content": "NEUTRINO", "bbox": [100, 200, 200, 800]},
                {"type": "text", "content": "OPEN SOURCE", "bbox": [700, 200, 800, 700]},
            ]
        }

        report = server.evaluate_ocr_results(
            detections=detections,
            expected_texts=["NEUTRINO", "OPEN SOURCE"],
            ideogram_json=ideogram_layout,
        )

        self.assertEqual(len(report["ideogram_checks"]), 2)
        first, second = report["ideogram_checks"]

        self.assertTrue(first["exact_match"])
        self.assertEqual(first["edit_distance"], 0)
        self.assertAlmostEqual(first["iou"], 1.0, places=4)
        self.assertTrue(first["passed"])

        # "OPEN SOURCE" vs "OPEN SOURE" -> edit distance 1, sim = 10/11 = 0.9091
        # BBox overlap: x=[250..700] width 450, y=[700..800] height 100 -> inter=45000
        # Union = 50000 + 50000 - 45000 = 55000 -> IoU = 45/55 = 0.8182
        self.assertFalse(second["exact_match"])
        self.assertEqual(second["edit_distance"], 1)
        self.assertAlmostEqual(second["similarity"], 10.0 / 11.0, places=3)
        self.assertAlmostEqual(second["iou"], 45.0 / 55.0, places=3)
        self.assertTrue(second["passed"])
        self.assertFalse(report["watermark_or_clutter"])

    def test_watermark_detection(self) -> None:
        detections = [
            {"text": "Shutterstock", "confidence": 0.95, "bbox": [400, 300, 500, 700]},
        ]
        report = server.evaluate_ocr_results(detections=detections)
        self.assertTrue(report["watermark_or_clutter"])
        self.assertIn("shutterstock", report["watermark_hits"])


class TestScoreCandidatesMath(unittest.TestCase):
    def test_diversity_repulsion_and_reference_drift(self) -> None:
        # Candidate A (highest prompt score) & Candidate B (near-duplicate of A)
        # Candidate C (slightly lower score, orthogonal to A -> diverse)
        # Reference R is identical to A.
        emb_a = [1.0, 0.0, 0.0]
        emb_b = [0.999, 0.0447, 0.0]  # cos_sim ~ 0.999 -> dist ~ 0.001 (< 0.08)
        emb_c = [0.0, 1.0, 0.0]       # cos_sim = 0.0   -> dist = 1.0 (>= 0.08)
        emb_ref = [1.0, 0.0, 0.0]

        res = server.rank_candidates_from_features(
            image_paths=["cand_a.png", "cand_b.png", "cand_c.png"],
            prompt_scores=[0.95, 0.92, 0.80],
            candidate_embeddings=[emb_a, emb_b, emb_c],
            ref_paths=["ref_0.png"],
            ref_embeddings=[emb_ref],
            top_k=2,
            min_diversity_dist=0.08,
        )

        selected_paths = [s["image_path"] for s in res["selected"]]
        self.assertEqual(selected_paths, ["cand_a.png", "cand_c.png"])
        self.assertEqual(len(res["pruned_duplicates"]), 1)
        self.assertEqual(res["pruned_duplicates"][0]["image_path"], "cand_b.png")
        self.assertGreaterEqual(res["selected_min_pairwise_dist"], 0.08)

        by_path = {e["image_path"]: e for e in res["ranked"]}
        self.assertAlmostEqual(by_path["cand_a.png"]["drift_score"], 0.0, places=4)
        self.assertFalse(by_path["cand_a.png"]["drift_warning"])
        self.assertAlmostEqual(by_path["cand_c.png"]["drift_score"], 1.0, places=4)
        self.assertTrue(by_path["cand_c.png"]["drift_warning"])

    def test_score_candidates_end_to_end_synthetic_images(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            ref = _make_pattern_png(td / "ref_red_circle.png", (256, 256), "red_circle")
            c1 = _make_pattern_png(td / "red_circle_1.png", (256, 256), "red_circle")
            c2 = _make_pattern_png(td / "red_circle_2.png", (256, 256), "red_circle_clone")
            c3 = _make_pattern_png(td / "blue_stripes.png", (256, 256), "blue_stripes")

            res = server.tool_score_candidates(
                image_paths=[c1, c2, c3],
                prompt="red circle graphic",
                ref_paths=[ref],
                top_k=2,
                min_diversity_dist=0.05,
            )
            self.assertTrue(res["ok"])
            selected_paths = [s["image_path"] for s in res["selected"]]
            # c1 and c2 are near-duplicates, so c2 must be repelled and c3 selected.
            self.assertEqual(len(selected_paths), 2)
            self.assertIn(c3, selected_paths)
            self.assertEqual(len(res["pruned_duplicates"]), 1)


class TestScrubWebRefs(unittest.TestCase):
    def test_resolution_aspect_and_watermark_filtering(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            good_1 = _make_pattern_png(td / "alpine_mountain_1.png", (640, 480), "blue_stripes")
            good_2 = _make_pattern_png(td / "alpine_mountain_2.png", (512, 512), "green_checker")
            tiny = _make_pattern_png(td / "tiny_thumb.png", (200, 200), "red_circle")
            banner = _make_pattern_png(td / "wide_banner.png", (2000, 400), "blue_stripes")
            wm_img = _make_pattern_png(td / "stock_photo.png", (640, 480), "red_circle")

            candidates = [
                {"image_path": good_1, "url": "https://example.org/alpine_1.png", "title": "Alpine mountain"},
                {"image_path": good_2, "url": "https://example.org/alpine_2.png", "title": "Alpine peak"},
                {"image_path": tiny, "url": "https://example.org/tiny.png", "title": "Tiny"},
                {"image_path": banner, "url": "https://example.org/banner.png", "title": "Banner"},
                {
                    "image_path": wm_img,
                    "url": "https://www.shutterstock.com/image/12345",
                    "title": "Mountain preview",
                },
                {
                    "image_path": good_2,
                    "url": "https://example.org/cluttered.png",
                    "title": "Alpine valley",
                    "ocr_detections": [
                        {"text": "GETTY IMAGES", "confidence": 0.98, "bbox": [400, 200, 550, 800]}
                    ],
                },
            ]

            res = server.tool_scrub_web_refs(
                candidates=candidates,
                query="alpine mountain",
                min_side=384,
                max_keep=3,
            )
            self.assertTrue(res["ok"])
            self.assertEqual(res["total_in"], 6)
            self.assertEqual(res["total_kept"], 2)
            kept_urls = {k["url"] for k in res["kept"]}
            self.assertEqual(
                kept_urls,
                {"https://example.org/alpine_1.png", "https://example.org/alpine_2.png"},
            )

            rejected_by_url = {r["url"]: r["reasons"] for r in res["rejected"]}
            self.assertTrue(any("low_resolution" in x for x in rejected_by_url["https://example.org/tiny.png"]))
            self.assertTrue(any("extreme_aspect" in x for x in rejected_by_url["https://example.org/banner.png"]))
            self.assertTrue(
                any("watermark_metadata" in x for x in rejected_by_url["https://www.shutterstock.com/image/12345"])
            )
            self.assertTrue(
                any("watermark_or_text_clutter" in x for x in rejected_by_url["https://example.org/cluttered.png"])
            )


class TestDetectRegionsAutoCrop(unittest.TestCase):
    def test_auto_crop_helper_and_fallback_tool(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            img_path = _make_pattern_png(td / "portrait.png", (400, 400), "red_circle")

            crop_path = server._save_auto_crop(
                image_path=img_path,
                norm_bbox=[250, 250, 750, 750],
                label="face",
                index=0,
                crop_dir=str(td / "crops"),
                pad_frac=0.10,
            )
            self.assertIsNotNone(crop_path)
            assert crop_path is not None
            self.assertTrue(os.path.isfile(crop_path))
            with Image.open(crop_path) as cropped:
                # 50% of 400 = 200px, +10% padding on each side = 240x240
                self.assertEqual(cropped.size, (240, 240))

            res = server.tool_detect_regions(
                image_path=img_path,
                queries=["face", "hand"],
                models_dir=str(td / "nonexistent_weights"),
            )
            self.assertTrue(res["ok"])
            self.assertEqual(res["image_size"], [400, 400])
            self.assertEqual(res["counts"], {"face": 0, "hand": 0})


class TestMcpStdioProtocol(unittest.TestCase):
    def test_stdio_initialize_list_and_call_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            img_a = _make_pattern_png(td / "alpha.png", (512, 512), "red_circle")
            img_b = _make_pattern_png(td / "beta.png", (512, 512), "blue_stripes")

            proc = subprocess.Popen(
                [sys.executable, str(HERE / "server.py")],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                bufsize=1,
            )
            assert proc.stdin is not None and proc.stdout is not None

            def rpc(payload: dict) -> dict:
                proc.stdin.write(json.dumps(payload) + "\n")
                proc.stdin.flush()
                line = proc.stdout.readline()
                self.assertTrue(line, "Expected JSON-RPC response line from server")
                return json.loads(line)

            try:
                # 1. initialize
                init_resp = rpc(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "initialize",
                        "params": {
                            "protocolVersion": "2024-11-05",
                            "capabilities": {},
                            "clientInfo": {"name": "tau-test", "version": "0.1.0"},
                        },
                    }
                )
                self.assertEqual(init_resp["id"], 1)
                self.assertEqual(init_resp["result"]["protocolVersion"], "2024-11-05")
                self.assertIn("0 MiB VRAM", init_resp["result"]["instructions"])

                # 2. notifications/initialized (no response expected)
                proc.stdin.write(
                    json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n"
                )
                proc.stdin.flush()

                # 3. tools/list
                list_resp = rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
                tool_names = [t["name"] for t in list_resp["result"]["tools"]]
                self.assertEqual(
                    tool_names,
                    ["verify_ocr", "detect_regions", "score_candidates", "scrub_web_refs"],
                )

                # 4. tools/call verify_ocr
                ocr_resp = rpc(
                    {
                        "jsonrpc": "2.0",
                        "id": 3,
                        "method": "tools/call",
                        "params": {
                            "name": "verify_ocr",
                            "arguments": {"image_path": img_a, "expected_texts": ["HELLO"]},
                        },
                    }
                )
                ocr_payload = json.loads(ocr_resp["result"]["content"][0]["text"])
                self.assertTrue(ocr_payload["ok"])
                self.assertEqual(ocr_payload["image_size"], [512, 512])

                # 5. tools/call score_candidates
                score_resp = rpc(
                    {
                        "jsonrpc": "2.0",
                        "id": 4,
                        "method": "tools/call",
                        "params": {
                            "name": "score_candidates",
                            "arguments": {
                                "image_paths": [img_a, img_b],
                                "prompt": "red circle",
                                "top_k": 2,
                                "min_diversity_dist": 0.08,
                            },
                        },
                    }
                )
                score_payload = json.loads(score_resp["result"]["content"][0]["text"])
                self.assertTrue(score_payload["ok"])
                self.assertEqual(len(score_payload["selected"]), 2)

                # 6. tools/call unknown tool -> JSON-RPC error -32601
                err_resp = rpc(
                    {
                        "jsonrpc": "2.0",
                        "id": 5,
                        "method": "tools/call",
                        "params": {"name": "no_such_tool", "arguments": {}},
                    }
                )
                self.assertIn("error", err_resp)
                self.assertEqual(err_resp["error"]["code"], -32601)
            finally:
                proc.stdin.close()
                proc.stdout.close()
                if proc.stderr is not None:
                    proc.stderr.close()
                proc.wait(timeout=5)
                self.assertEqual(proc.returncode, 0)


if __name__ == "__main__":
    unittest.main()
