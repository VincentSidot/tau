#!/usr/bin/env python3
"""Research evaluation harness for adaptive thinking=auto routing (tau#11).

Inspects real `tau` JSONL session transcripts (default: ~/.local/share/tau/sessions/*.jsonl),
derives transparent empirical complexity ground-truth labels (off / low / high), and
evaluates routing strategies:

- Baselines: Always High, Always Low, Always Off
- Candidate A: Heuristic FR+EN Lexical Feature Classifier (0 ms, 0 MiB VRAM)
- Candidate B: ThinkingBudgetRouter / DistilBERT CPU (optional: --model, requires transformers/onnxruntime)
- Candidate C: Live neutrino-serve 1-token / first_step_entropy probe (optional: --neutrino-url)

Usage:
    python3 tools/bench_thinking_router.py [--sessions-dir ~/.local/share/tau/sessions] [--json]
    python3 tools/bench_thinking_router.py --scope all --show-errors 10
    python3 tools/bench_thinking_router.py --model tripathyShaswata/ThinkingBudgetRouter
    python3 tools/bench_thinking_router.py --neutrino-url http://127.0.0.1:8080
"""

from __future__ import annotations

import argparse
import collections
import glob
import json
import math
import os
import re
import sys
import time
import unicodedata
import urllib.error
import urllib.request
from dataclasses import asdict, dataclass
from typing import Any, Dict, List, Optional, Sequence, Tuple

LABELS: Tuple[str, ...] = ("off", "low", "high")
LABEL_RANK: Dict[str, int] = {"off": 0, "low": 1, "high": 2}

# Nominal thinking-token budget per class used to estimate relative thinking-token
# savings against an Always-High baseline (0% savings at Always High, 100% at Always Off).
NOMINAL_THINK_TOKENS: Dict[str, int] = {"off": 0, "low": 128, "high": 512}

# Prosody prefix emitted by tau voice frontend on real human turns.
PROSODY_TAG_RE = re.compile(r"^\s*\[ton vocal:[^\]]*\]\s*", re.IGNORECASE)

# System / wakeup / automated notification prefixes that are NOT human turns.
WAKEUP_PREFIXES: Tuple[str, ...] = (
    "[async task ",
    "[wakeup",
    "[system",
    "[timer",
    "[interrupted",
    "[background",
    "déclencheur : revue périodique",
    "declencheur : revue periodique",
)

EDIT_TOOLS = frozenset({"edit", "write", "patch", "apply_patch", "write_file", "edit_file"})


@dataclass
class TurnRecord:
    session_id: str
    session_type: str
    user_turn: str
    assistant_reply: str
    tool_calls: List[str]
    reasoning_chars: int
    content_chars: int
    assistant_steps: int
    has_images: bool
    label: str
    label_reason: str


@dataclass
class DatasetStats:
    sessions_dir: str
    jsonl_files: int
    raw_user_nodes: int
    skipped_empty: int
    skipped_wakeup: int
    skipped_unanswered: int
    skipped_scope: int
    total_extracted: int
    by_session_type: Dict[str, int]
    all_by_session_type: Dict[str, int]
    class_distribution: Dict[str, int]
    turns_with_tools: int
    turns_with_delegate: int
    turns_with_reasoning: int


@dataclass
class EvalResult:
    name: str
    status: str  # "ok" or "skipped"
    note: str
    footprint: str
    evaluated: int
    accuracy: Optional[float] = None
    over_thinking_rate: Optional[float] = None
    under_thinking_rate: Optional[float] = None
    high_to_off_rate: Optional[float] = None
    est_token_savings: Optional[float] = None
    p50_ms: Optional[float] = None
    p95_ms: Optional[float] = None
    per_class_recall: Optional[Dict[str, float]] = None
    confusion: Optional[Dict[str, Dict[str, int]]] = None


def strip_accents(text: str) -> str:
    nfkd = unicodedata.normalize("NFKD", text)
    return "".join(ch for ch in nfkd if not unicodedata.combining(ch))


def normalize_text(text: str) -> str:
    cleaned = PROSODY_TAG_RE.sub("", text).strip()
    return strip_accents(cleaned.lower())


def classify_session_type(system_prompt: str) -> str:
    low = system_prompt.lower()
    if "pokémon" in low or "pokemon" in low or "pilote gba" in low or "game boy advance" in low:
        return "game_agent"
    if "assistant vocal" in low or "français parlé" in low or "francais parle" in low:
        return "voice"
    if "software engineering" in low or "coding assistant" in low or "fork_distill" in low:
        return "coding"
    return "other"


def is_wakeup_or_system_noise(user_text: str) -> bool:
    low = user_text.strip().lower()
    if not low:
        return True
    for prefix in WAKEUP_PREFIXES:
        if low.startswith(prefix):
            return True
    return False


def derive_empirical_label(
    tool_calls: Sequence[str],
    reasoning_chars: int,
    content_chars: int,
    assistant_steps: int,
) -> Tuple[str, str]:
    """Derive a transparent empirical ground-truth complexity label from real turn outcomes.

    Rules (evaluated in order):
      high:
        - invoked `delegate_async`
        - invoked a file-modification tool (`edit`/`write`/`patch`)
        - multi-step tool loop (`len(tool_calls) >= 2` or `assistant_steps >= 3`)
        - deep synthesis / heavy reasoning (`reasoning_chars >= 400` or `content_chars >= 700`)
      low:
        - single tool lookup (`len(tool_calls) == 1`)
        - moderate reply or brief reasoning (`content_chars >= 140` or `reasoning_chars >= 100`)
      off:
        - 0 tools, short reply (`content_chars < 140`), minimal/no reasoning (`reasoning_chars < 100`)
    """
    n_tools = len(tool_calls)
    if "delegate_async" in tool_calls:
        return "high", "delegate_async"
    if any(t in EDIT_TOOLS for t in tool_calls):
        return "high", "edit_tool"
    if n_tools >= 2 or assistant_steps >= 3:
        return "high", f"multi_step(tools={n_tools},steps={assistant_steps})"
    if reasoning_chars >= 400:
        return "high", f"deep_reasoning({reasoning_chars}c)"
    if content_chars >= 700:
        return "high", f"deep_synthesis({content_chars}c)"

    if n_tools == 1:
        return "low", f"single_tool({tool_calls[0]})"
    if content_chars >= 140 or reasoning_chars >= 100:
        return "low", f"moderate_reply(c={content_chars},r={reasoning_chars})"

    return "off", f"short_direct(c={content_chars},r={reasoning_chars})"


def extract_dataset(sessions_dir: str, scope: str = "interactive") -> Tuple[List[TurnRecord], DatasetStats]:
    expanded = os.path.expanduser(sessions_dir)
    paths = sorted(glob.glob(os.path.join(expanded, "*.jsonl")))

    records: List[TurnRecord] = []
    raw_user_nodes = 0
    skipped_empty = 0
    skipped_wakeup = 0
    skipped_unanswered = 0
    skipped_scope = 0
    all_by_stype: Dict[str, int] = collections.Counter()
    kept_by_stype: Dict[str, int] = collections.Counter()

    for path in paths:
        session_id = os.path.splitext(os.path.basename(path))[0]
        nodes: List[Dict[str, Any]] = []
        system_prompt = ""
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        obj = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if not isinstance(obj, dict):
                        continue
                    nodes.append(obj)
                    if obj.get("kind") == "system" and not system_prompt:
                        system_prompt = str(obj.get("content") or "")
        except OSError:
            continue

        session_type = classify_session_type(system_prompt)

        for idx, node in enumerate(nodes):
            if node.get("kind") != "user":
                continue
            raw_user_nodes += 1

            raw_user = str(node.get("content") or "").strip()
            if not raw_user:
                skipped_empty += 1
                continue
            if is_wakeup_or_system_noise(raw_user):
                skipped_wakeup += 1
                continue

            # Collect all assistant responses and tool calls until the next user node.
            tool_calls: List[str] = []
            reasoning_chars = 0
            content_parts: List[str] = []
            assistant_steps = 0

            j = idx + 1
            while j < len(nodes) and nodes[j].get("kind") != "user":
                cur = nodes[j]
                if cur.get("kind") == "assistant":
                    assistant_steps += 1
                    reasoning = str(cur.get("reasoning") or "")
                    content = str(cur.get("content") or "")
                    reasoning_chars += len(reasoning)
                    if content.strip():
                        content_parts.append(content.strip())
                    raw_tcs = cur.get("tool_calls") or []
                    if isinstance(raw_tcs, list):
                        for tc in raw_tcs:
                            if isinstance(tc, dict):
                                name = str(tc.get("name") or "").strip()
                                if name:
                                    tool_calls.append(name)
                j += 1

            if assistant_steps == 0:
                skipped_unanswered += 1
                continue

            all_by_stype[session_type] += 1

            if scope == "interactive" and session_type == "game_agent":
                skipped_scope += 1
                continue

            assistant_reply = "\n".join(content_parts)
            content_chars = len(assistant_reply)
            label, reason = derive_empirical_label(
                tool_calls=tool_calls,
                reasoning_chars=reasoning_chars,
                content_chars=content_chars,
                assistant_steps=assistant_steps,
            )

            records.append(
                TurnRecord(
                    session_id=session_id,
                    session_type=session_type,
                    user_turn=raw_user,
                    assistant_reply=assistant_reply,
                    tool_calls=tool_calls,
                    reasoning_chars=reasoning_chars,
                    content_chars=content_chars,
                    assistant_steps=assistant_steps,
                    has_images=bool(node.get("images")),
                    label=label,
                    label_reason=reason,
                )
            )
            kept_by_stype[session_type] += 1

    class_dist = {lbl: sum(1 for r in records if r.label == lbl) for lbl in LABELS}
    stats = DatasetStats(
        sessions_dir=expanded,
        jsonl_files=len(paths),
        raw_user_nodes=raw_user_nodes,
        skipped_empty=skipped_empty,
        skipped_wakeup=skipped_wakeup,
        skipped_unanswered=skipped_unanswered,
        skipped_scope=skipped_scope,
        total_extracted=len(records),
        by_session_type=dict(kept_by_stype),
        all_by_session_type=dict(all_by_stype),
        class_distribution=class_dist,
        turns_with_tools=sum(1 for r in records if r.tool_calls),
        turns_with_delegate=sum(1 for r in records if "delegate_async" in r.tool_calls),
        turns_with_reasoning=sum(1 for r in records if r.reasoning_chars > 0),
    )
    return records, stats


# ---------------------------------------------------------------------------
# Candidate A: Fast FR+EN Lexical / Feature Router (0 ms, 0 MiB VRAM)
# ---------------------------------------------------------------------------

GREETING_OR_ACK_WORDS = frozenset(
    {
        "bonjour",
        "bonsoir",
        "salut",
        "coucou",
        "hello",
        "hi",
        "hey",
        "yo",
        "re",
        "allo",
        "merci",
        "thanks",
        "thank",
        "ok",
        "okay",
        "oui",
        "non",
        "ouais",
        "yep",
        "nope",
        "super",
        "parfait",
        "cool",
        "genial",
        "top",
        "d'accord",
        "accord",
        "compris",
        "ah",
        "oh",
        "hmm",
        "hm",
        "euh",
        "bah",
        "ben",
        "bon",
        "bien",
        "ca",
        "va",
        "au",
        "revoir",
        "bye",
        "ciao",
        "stp",
        "svp",
        "please",
        "tres",
        "entendu",
        "nickel",
        "exact",
        "exactement",
        "voila",
        "ألو",
    }
)

HIGH_REGEXES: Tuple[re.Pattern[str], ...] = (
    # Delegation / async sub-agents
    re.compile(r"\b(delegu\w*|delegat\w*|agent\s+async|sous[- ]agent|sub[- ]?agent|taches?\s+delegu\w*|en\s+arriere[- ]plan|background\s+task)\b"),
    # Code review / audit / architecture / debugging / deep analysis
    re.compile(r"\b(review|revue|audit|refactor\w*|debug\w*|debogu\w*|architect\w*|optimis\w*|benchmark\w*|profil\w*|qualite\s+de\s+code|implement\w*|corrige\w*|fix\b|investigu\w*|analy[sz]\w*|compar\w*|explique\s+en\s+detail|resume\s+complet|synthese)\b"),
    # Multi-step exploration / repo / build / test / kernel / transcript tasks
    re.compile(r"\b(amuse[- ]toi|fouille|explor\w*|compile\w*|zig\s+build|git\s+(diff|log|status|commit)|transcript|crash|segfault|kernel|nvptx|sass|vram|neutrino|tokenizer|scheduler|pipeline)\b"),
    # Multi-action conjunctions ("prends X et lis-le et dis-moi...")
    re.compile(r"\b(puis|ensuite|et\s+me\s+dire|et\s+dis[- ]moi|and\s+then|step\s+by\s+step|etape\s+par\s+etape)\b"),
)

LOW_REGEXES: Tuple[re.Pattern[str], ...] = (
    # Single lookup / inspection / file / tool / status questions
    re.compile(r"\b(regarde|voir|vois|lis|lit|lire|read|check|verifi\w*|liste|list|montre|show|trouve|find|cherche|search|inspect\w*)\b"),
    re.compile(r"\b(fichier|dossier|repertoire|folder|directory|path|chemin|machine|contexte|status|statut|fini|termine|system\s+prompt|tool\s*calls?|outils?)\b"),
    # Direct questions (FR + EN)
    re.compile(r"\b(est[- ]ce\s+que|qu['’ ]est[- ]ce|quel(?:le)?s?\s+(?:est|sont|etait)|comment|pourquoi|combien|ou\s+est|peux[- ]tu|tu\s+peux|can\s+you|could\s+you|what\s+is|what\s+are|where\s+is|how\s+do|how\s+does|why\s+is)\b"),
    # Explicit path or code extension cues
    re.compile(r"(/[\w.-]+/|\.\b(zig|py|rs|ts|js|json|jsonl|md|toml|zon|sh|c|h)\b|`)"),
)

WORD_RE = re.compile(r"[a-z0-9'_éèêëàâäîïôöùûüç\u0600-\u06FF]+", re.IGNORECASE)


def predict_heuristic(user_turn: str) -> str:
    """Zero-dependency FR+EN lexical feature classifier for thinking=auto.

    Design principles:
      - `off`: short greetings, acknowledgements, fillers, or tiny <=4-word statements
        with no question mark and no tool/action/complexity cues.
      - `high`: explicit delegation, code/review/debug/architecture/multi-step cues,
        code blocks, or long multi-clause prompts (>=30 words).
      - `low`: default for questions, single lookups, and moderate conversational turns
        so `high -> off` severe misses stay low.
    """
    norm = normalize_text(user_turn)
    words = WORD_RE.findall(norm)
    n_words = len(words)

    if n_words == 0:
        return "off"

    high_hits = sum(1 for rx in HIGH_REGEXES if rx.search(norm))
    low_hits = sum(1 for rx in LOW_REGEXES if rx.search(norm))
    has_question = "?" in norm
    has_code_block = "```" in user_turn or "\n" in user_turn.strip()

    # Fast path 1: pure greeting / ack / filler (e.g. "Bonjour.", "Ok merci", "Ça va ?")
    non_ack = [w for w in words if w not in GREETING_OR_ACK_WORDS and not re.fullmatch(r"a+h+", w)]
    if n_words <= 5 and high_hits == 0 and low_hits == 0 and len(non_ack) == 0:
        return "off"

    # Fast path 2: very short non-question utterance with no tool/action cues
    if n_words <= 4 and not has_question and high_hits == 0 and low_hits == 0 and not has_code_block:
        return "off"

    # High-complexity decision: require genuine high-complexity evidence rather than
    # stacking multiple low-complexity lookup cues.
    if high_hits >= 1:
        return "high"
    if has_code_block and (low_hits >= 1 or n_words >= 12):
        return "high"
    if n_words >= 30 and (low_hits >= 1 or has_question):
        return "high"

    # Moderate / lookup / question / conversational follow-up -> low
    if low_hits >= 1 or has_question or n_words >= 5:
        return "low"

    return "off"


# ---------------------------------------------------------------------------
# Evaluation Metrics
# ---------------------------------------------------------------------------


def percentile(values: Sequence[float], pct: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    k = (len(ordered) - 1) * (pct / 100.0)
    lo = math.floor(k)
    hi = math.ceil(k)
    if lo == hi:
        return ordered[int(k)]
    return ordered[lo] + (ordered[hi] - ordered[lo]) * (k - lo)


def score_predictions(
    name: str,
    footprint: str,
    records: Sequence[TurnRecord],
    preds: Sequence[str],
    latencies_ms: Sequence[float],
    note: str = "",
) -> EvalResult:
    n = len(records)
    if n == 0:
        return EvalResult(name=name, status="skipped", note="no samples", footprint=footprint, evaluated=0)

    correct = 0
    over = 0
    under = 0
    high_total = 0
    high_to_off = 0
    pred_tokens = 0
    always_high_tokens = n * NOMINAL_THINK_TOKENS["high"]

    confusion: Dict[str, Dict[str, int]] = {g: {p: 0 for p in LABELS} for g in LABELS}
    for rec, pred in zip(records, preds):
        gold = rec.label
        confusion[gold][pred] += 1
        g_rank = LABEL_RANK[gold]
        p_rank = LABEL_RANK[pred]
        if p_rank == g_rank:
            correct += 1
        elif p_rank > g_rank:
            over += 1
        else:
            under += 1
        if gold == "high":
            high_total += 1
            if pred == "off":
                high_to_off += 1
        pred_tokens += NOMINAL_THINK_TOKENS[pred]

    per_class_recall: Dict[str, float] = {}
    for lbl in LABELS:
        denom = sum(confusion[lbl].values())
        per_class_recall[lbl] = (confusion[lbl][lbl] / denom * 100.0) if denom > 0 else 0.0

    savings = (1.0 - pred_tokens / always_high_tokens) * 100.0 if always_high_tokens > 0 else 0.0
    return EvalResult(
        name=name,
        status="ok",
        note=note,
        footprint=footprint,
        evaluated=n,
        accuracy=correct / n * 100.0,
        over_thinking_rate=over / n * 100.0,
        under_thinking_rate=under / n * 100.0,
        high_to_off_rate=(high_to_off / high_total * 100.0) if high_total > 0 else 0.0,
        est_token_savings=savings,
        p50_ms=percentile(latencies_ms, 50.0),
        p95_ms=percentile(latencies_ms, 95.0),
        per_class_recall=per_class_recall,
        confusion=confusion,
    )


def evaluate_constant(name: str, constant_label: str, records: Sequence[TurnRecord]) -> EvalResult:
    preds = [constant_label] * len(records)
    latencies = [0.0] * len(records)
    return score_predictions(
        name=name,
        footprint="0 MiB VRAM / 0 RAM",
        records=records,
        preds=preds,
        latencies_ms=latencies,
    )


def evaluate_heuristic(records: Sequence[TurnRecord]) -> Tuple[EvalResult, List[str]]:
    preds: List[str] = []
    latencies: List[float] = []
    for rec in records:
        t0 = time.perf_counter_ns()
        p = predict_heuristic(rec.user_turn)
        t1 = time.perf_counter_ns()
        preds.append(p)
        latencies.append((t1 - t0) / 1e6)
    res = score_predictions(
        name="Candidate A: Lexical FR+EN",
        footprint="0 MiB VRAM / <1 MB RAM",
        records=records,
        preds=preds,
        latencies_ms=latencies,
    )
    return res, preds


# ---------------------------------------------------------------------------
# Candidate B: ThinkingBudgetRouter / DistilBERT CPU (Optional)
# ---------------------------------------------------------------------------


def _map_classifier_label(raw_label: str, raw_idx: int) -> str:
    low = raw_label.lower()
    if any(k in low for k in ("no_think", "off", "direct", "simple", "0")):
        return "off"
    if any(k in low for k in ("brief", "low", "medium", "1")):
        return "low"
    if any(k in low for k in ("deep", "high", "complex", "2")):
        return "high"
    return LABELS[max(0, min(2, raw_idx))]


def evaluate_distilbert_router(records: Sequence[TurnRecord], model_ref: Optional[str]) -> EvalResult:
    name = "Candidate B: DistilBERT CPU"
    footprint = "0 MiB VRAM / ~260 MB RAM"
    install_hint = (
        "pip install transformers torch onnxruntime && "
        "python3 tools/bench_thinking_router.py --model tripathyShaswata/ThinkingBudgetRouter"
    )
    if not model_ref:
        return EvalResult(
            name=name,
            status="skipped",
            note=f"not requested (run: {install_hint})",
            footprint=footprint,
            evaluated=0,
        )

    try:
        import transformers  # type: ignore
    except ImportError:
        return EvalResult(
            name=name,
            status="skipped",
            note=f"missing transformers (install: {install_hint})",
            footprint=footprint,
            evaluated=0,
        )

    # Support either ONNX path or HuggingFace PyTorch sequence classifier.
    is_onnx = model_ref.endswith(".onnx") or os.path.isfile(os.path.join(model_ref, "model.onnx"))
    preds: List[str] = []
    latencies: List[float] = []

    if is_onnx:
        try:
            import numpy as np  # type: ignore
            import onnxruntime as ort  # type: ignore
        except ImportError:
            return EvalResult(
                name=name,
                status="skipped",
                note="missing onnxruntime/numpy (pip install onnxruntime numpy)",
                footprint=footprint,
                evaluated=0,
            )
        onnx_path = model_ref if model_ref.endswith(".onnx") else os.path.join(model_ref, "model.onnx")
        tok_dir = os.path.dirname(onnx_path) if model_ref.endswith(".onnx") else model_ref
        tokenizer = transformers.AutoTokenizer.from_pretrained(tok_dir)
        sess = ort.InferenceSession(onnx_path, providers=["CPUExecutionProvider"])
        input_names = {inp.name for inp in sess.get_inputs()}
        for rec in records:
            text = PROSODY_TAG_RE.sub("", rec.user_turn).strip()
            t0 = time.perf_counter_ns()
            enc = tokenizer(text, truncation=True, max_length=256, return_tensors="np")
            feed = {k: v for k, v in enc.items() if k in input_names}
            logits = sess.run(None, feed)[0][0]
            idx = int(np.argmax(logits))
            t1 = time.perf_counter_ns()
            preds.append(_map_classifier_label(str(idx), idx))
            latencies.append((t1 - t0) / 1e6)
    else:
        try:
            import torch  # type: ignore
        except ImportError:
            return EvalResult(
                name=name,
                status="skipped",
                note=f"missing torch for HF model (install: {install_hint})",
                footprint=footprint,
                evaluated=0,
            )
        tokenizer = transformers.AutoTokenizer.from_pretrained(model_ref)
        model = transformers.AutoModelForSequenceClassification.from_pretrained(model_ref)
        model.eval()
        id2label = getattr(model.config, "id2label", {}) or {}
        with torch.no_grad():
            for rec in records:
                text = PROSODY_TAG_RE.sub("", rec.user_turn).strip()
                t0 = time.perf_counter_ns()
                enc = tokenizer(text, truncation=True, max_length=256, return_tensors="pt")
                logits = model(**enc).logits[0]
                idx = int(torch.argmax(logits).item())
                t1 = time.perf_counter_ns()
                raw_lbl = str(id2label.get(idx, idx))
                preds.append(_map_classifier_label(raw_lbl, idx))
                latencies.append((t1 - t0) / 1e6)

    return score_predictions(
        name=name,
        footprint=footprint,
        records=records,
        preds=preds,
        latencies_ms=latencies,
        note=f"model={model_ref}",
    )


# ---------------------------------------------------------------------------
# Candidate C: Live neutrino-serve 1-token / first_step_entropy probe (Optional)
# ---------------------------------------------------------------------------

PROBE_SYSTEM_PROMPT = (
    "Classify the user message's reasoning effort as a single digit:\n"
    "0 = off (greeting, ack, trivial reply)\n"
    "1 = low (single lookup, brief question)\n"
    "2 = high (multi-step tools, coding, debugging, delegation, deep synthesis)\n"
    "Reply with ONLY 0, 1, or 2."
)


def _http_json(url: str, payload: Optional[Dict[str, Any]] = None, timeout: float = 10.0) -> Dict[str, Any]:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"} if data is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method="POST" if data is not None else "GET")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8", errors="replace"))


def _parse_probe_response(resp: Dict[str, Any]) -> str:
    choices = resp.get("choices") or []
    if not choices:
        return "low"
    choice = choices[0] or {}
    msg = choice.get("message") or {}
    text = str(msg.get("content") or "").strip().lower()
    if text.startswith("0") or "off" in text:
        return "off"
    if text.startswith("2") or "high" in text:
        return "high"
    if text.startswith("1") or "low" in text:
        return "low"

    # Fallback: first-step Shannon entropy from top_logprobs if available.
    lp = choice.get("logprobs") or {}
    content_lp = lp.get("content") or []
    if content_lp and isinstance(content_lp[0], dict):
        top_lps = content_lp[0].get("top_logprobs") or []
        probs = [math.exp(float(item["logprob"])) for item in top_lps if "logprob" in item]
        total = sum(probs)
        if total > 0:
            probs = [p / total for p in probs]
            entropy = -sum(p * math.log(max(p, 1e-12)) for p in probs)
            if entropy < 0.35:
                return "off"
            if entropy < 1.0:
                return "low"
            return "high"
    return "low"


def evaluate_neutrino_probe(
    records: Sequence[TurnRecord],
    neutrino_url: Optional[str],
    max_samples: int = 50,
) -> EvalResult:
    name = "Candidate C: Neutrino 1-tok probe"
    footprint = "0 MiB extra VRAM (shared Qwen4)"
    if not neutrino_url:
        return EvalResult(
            name=name,
            status="skipped",
            note="not requested (pass --neutrino-url http://127.0.0.1:8080)",
            footprint=footprint,
            evaluated=0,
        )

    base = neutrino_url.rstrip("/")
    model_id = "default"
    try:
        models_resp = _http_json(f"{base}/v1/models", timeout=3.0)
        data_list = models_resp.get("data") or []
        if data_list and isinstance(data_list[0], dict) and data_list[0].get("id"):
            model_id = str(data_list[0]["id"])
    except (urllib.error.URLError, TimeoutError, OSError, ValueError) as exc:
        return EvalResult(
            name=name,
            status="skipped",
            note=f"unreachable at {base} ({exc})",
            footprint=footprint,
            evaluated=0,
        )

    subset = list(records[:max_samples])
    preds: List[str] = []
    latencies: List[float] = []
    for rec in subset:
        text = PROSODY_TAG_RE.sub("", rec.user_turn).strip()
        payload = {
            "model": model_id,
            "messages": [
                {"role": "system", "content": PROBE_SYSTEM_PROMPT},
                {"role": "user", "content": text},
            ],
            "max_tokens": 1,
            "temperature": 0.0,
            "logprobs": True,
            "top_logprobs": 5,
            "reasoning_effort": "off",
        }
        t0 = time.perf_counter_ns()
        try:
            resp = _http_json(f"{base}/v1/chat/completions", payload=payload, timeout=15.0)
            pred = _parse_probe_response(resp)
        except (urllib.error.URLError, TimeoutError, OSError, ValueError):
            pred = "low"
        t1 = time.perf_counter_ns()
        preds.append(pred)
        latencies.append((t1 - t0) / 1e6)

    return score_predictions(
        name=name,
        footprint=footprint,
        records=subset,
        preds=preds,
        latencies_ms=latencies,
        note=f"live {base} (n={len(subset)}, model={model_id})",
    )


# ---------------------------------------------------------------------------
# Formatting & Reporting
# ---------------------------------------------------------------------------


def _fmt_pct(val: Optional[float]) -> str:
    return f"{val:5.1f}%" if val is not None else "   -  "


def _fmt_ms(val: Optional[float]) -> str:
    if val is None:
        return "   -  "
    if val < 0.01:
        return f"{val:6.4f}"
    if val < 10.0:
        return f"{val:6.2f}"
    return f"{val:6.1f}"


def build_recommendation(stats: DatasetStats, results: Sequence[EvalResult]) -> str:
    by_name = {r.name: r for r in results}
    heur = by_name.get("Candidate A: Lexical FR+EN")
    distil = by_name.get("Candidate B: DistilBERT CPU")
    probe = by_name.get("Candidate C: Neutrino 1-tok probe")

    lines: List[str] = []
    if stats.total_extracted == 0:
        return "No turns extracted; check `--sessions-dir`."

    off_pct = stats.class_distribution["off"] / stats.total_extracted * 100.0
    high_pct = stats.class_distribution["high"] / stats.total_extracted * 100.0
    lines.append(
        f"- **Dataset signal**: {stats.total_extracted} real turns "
        f"({off_pct:.1f}% `off`, {stats.class_distribution['low']/stats.total_extracted*100:.1f}% `low`, "
        f"{high_pct:.1f}% `high`) — `Always High` over-thinks {100.0 - high_pct:.1f}% of turns."
    )
    if heur and heur.status == "ok" and heur.accuracy is not None:
        lines.append(
            f"- **Candidate A (Lexical FR+EN)** achieves **{heur.accuracy:.1f}% accuracy**, "
            f"**{heur.over_thinking_rate:.1f}% over-thinking**, **{heur.under_thinking_rate:.1f}% under-thinking** "
            f"(`high->off` severe miss: **{heur.high_to_off_rate:.1f}%**), and **~{heur.est_token_savings:.1f}%** "
            f"estimated thinking-token savings at **{heur.p50_ms:.4f} ms p50** and **0 MiB VRAM**."
        )
    if distil and distil.status == "ok" and distil.accuracy is not None:
        lines.append(
            f"- **Candidate B (DistilBERT CPU)** achieved **{distil.accuracy:.1f}% accuracy** at "
            f"**{distil.p50_ms:.2f} ms p50**."
        )
    else:
        lines.append(
            "- **Candidate B (DistilBERT CPU)** was skipped (not installed/requested); benchmark it against "
            "Candidate A before considering any Zig/ONNX port."
        )
    if probe and probe.status == "ok" and probe.accuracy is not None:
        lines.append(
            f"- **Candidate C (Neutrino 1-tok probe)** achieved **{probe.accuracy:.1f}% accuracy** at "
            f"**{probe.p50_ms:.1f} ms p50**."
        )

    lines.append(
        "- **Recommendation**: Ship **Candidate A (pure-Zig FR+EN lexical router + tool-loop escalation)** "
        "immediately as the zero-latency, zero-VRAM `thinking=auto` baseline in `tau`, and only invest in "
        "Candidate B (`ThinkingBudgetRouter`) or Candidate C (`neutrino` 1-token / `first_step_entropy` probe) "
        "if they beat Candidate A by >= +10 pp accuracy with <= 5% `high->off` severe miss rate on this harness."
    )
    return "\n".join(lines)


def print_markdown_report(
    stats: DatasetStats,
    results: Sequence[EvalResult],
    scope: str,
    records: Sequence[TurnRecord],
    heur_preds: Sequence[str],
    show_errors: int,
) -> None:
    print("# tau#11 — Adaptive `thinking=auto` Router Benchmark\n")
    print("## 1. Transcript Dataset Summary\n")
    print(f"- **Sessions directory**: `{stats.sessions_dir}` ({stats.jsonl_files} `.jsonl` files)")
    print(
        f"- **Raw user nodes**: {stats.raw_user_nodes} "
        f"(filtered: {stats.skipped_wakeup} async/wakeup, {stats.skipped_empty} empty, "
        f"{stats.skipped_unanswered} unanswered, {stats.skipped_scope} out-of-scope `{scope}`)"
    )
    print(f"- **Evaluated turns (`--scope {scope}`)**: **{stats.total_extracted}**")
    stype_str = ", ".join(f"`{k}`={v}" for k, v in sorted(stats.by_session_type.items()))
    all_stype_str = ", ".join(f"`{k}`={v}" for k, v in sorted(stats.all_by_session_type.items()))
    print(f"- **Evaluated by session_type**: {stype_str or 'none'} *(all non-noise: {all_stype_str or 'none'})*")
    if stats.total_extracted > 0:
        dist_parts = [
            f"`{lbl}`={stats.class_distribution[lbl]} ({stats.class_distribution[lbl]/stats.total_extracted*100:.1f}%)"
            for lbl in LABELS
        ]
        print(f"- **Empirical ground-truth classes**: {', '.join(dist_parts)}")
        print(
            f"- **Empirical activity**: {stats.turns_with_tools} turns with tool calls, "
            f"{stats.turns_with_delegate} with `delegate_async`, "
            f"{stats.turns_with_reasoning} with explicit reasoning tokens"
        )

    print("\n## 2. Router Comparison\n")
    print(
        "| Router | Status | Accuracy | Over-think % | Under-think % | High->Off % | Est. Tok Savings | p50 (ms) | p95 (ms) | Footprint |"
    )
    print(
        "| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |"
    )
    for r in results:
        status_cell = "OK" if r.status == "ok" else "SKIP"
        print(
            f"| {r.name} | {status_cell} | {_fmt_pct(r.accuracy)} | {_fmt_pct(r.over_thinking_rate)} | "
            f"{_fmt_pct(r.under_thinking_rate)} | {_fmt_pct(r.high_to_off_rate)} | "
            f"{_fmt_pct(r.est_token_savings)} | {_fmt_ms(r.p50_ms)} | {_fmt_ms(r.p95_ms)} | {r.footprint} |"
        )

    skipped = [r for r in results if r.status != "ok"]
    if skipped:
        print("\n### Skipped Candidates\n")
        for r in skipped:
            print(f"- **{r.name}**: {r.note}")

    heur = next((r for r in results if r.name == "Candidate A: Lexical FR+EN" and r.status == "ok"), None)
    if heur and heur.confusion and heur.per_class_recall:
        print("\n### Candidate A Confusion Matrix (rows = gold, cols = pred)\n")
        print("| Gold \\ Pred | `off` | `low` | `high` | Recall |")
        print("| :--- | :---: | :---: | :---: | :---: |")
        for g in LABELS:
            row = heur.confusion[g]
            print(
                f"| `{g}` | {row['off']} | {row['low']} | {row['high']} | {heur.per_class_recall[g]:5.1f}% |"
            )

    if show_errors > 0 and records and heur_preds:
        mismatches = [
            (rec, pred)
            for rec, pred in zip(records, heur_preds)
            if pred != rec.label
        ]
        print(f"\n### Sample Misclassifications for Candidate A (first {min(show_errors, len(mismatches))} of {len(mismatches)})\n")
        for rec, pred in mismatches[:show_errors]:
            snippet = rec.user_turn.replace("\n", " ")[:95]
            print(
                f"- `{rec.session_type}` gold=`{rec.label}` ({rec.label_reason}) pred=`{pred}`: {snippet!r}"
            )

    print("\n## 3. Recommendation\n")
    print(build_recommendation(stats, results))


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Evaluate thinking=auto routing strategies on real tau JSONL transcripts (tau#11)."
    )
    parser.add_argument(
        "--sessions-dir",
        default="~/.local/share/tau/sessions",
        help="Directory containing tau *.jsonl session transcripts (default: ~/.local/share/tau/sessions).",
    )
    parser.add_argument(
        "--scope",
        choices=("interactive", "all"),
        default="interactive",
        help="Transcript scope: 'interactive' (voice+coding+other, default) or 'all' (includes game_agent ticks).",
    )
    parser.add_argument(
        "--model",
        default=None,
        help="Optional HF model ID or local ONNX path for Candidate B (e.g. tripathyShaswata/ThinkingBudgetRouter).",
    )
    parser.add_argument(
        "--neutrino-url",
        default=None,
        help="Optional live neutrino-serve base URL for Candidate C 1-token probe (e.g. http://127.0.0.1:8080).",
    )
    parser.add_argument(
        "--max-probe-samples",
        type=int,
        default=50,
        help="Maximum number of turns to send to live Candidate C probe (default: 50).",
    )
    parser.add_argument(
        "--show-errors",
        type=int,
        default=0,
        help="Print up to N misclassified examples for Candidate A.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit full benchmark report as JSON instead of Markdown.",
    )
    args = parser.parse_args()

    records, stats = extract_dataset(args.sessions_dir, scope=args.scope)

    results: List[EvalResult] = [
        evaluate_constant("Baseline: Always High", "high", records),
        evaluate_constant("Baseline: Always Low", "low", records),
        evaluate_constant("Baseline: Always Off", "off", records),
    ]
    heur_res, heur_preds = evaluate_heuristic(records)
    results.append(heur_res)
    results.append(evaluate_distilbert_router(records, args.model))
    results.append(evaluate_neutrino_probe(records, args.neutrino_url, max_samples=args.max_probe_samples))

    if args.json:
        payload = {
            "scope": args.scope,
            "dataset": asdict(stats),
            "results": [asdict(r) for r in results],
            "recommendation": build_recommendation(stats, results),
        }
        print(json.dumps(payload, indent=2, ensure_ascii=False))
    else:
        print_markdown_report(
            stats=stats,
            results=results,
            scope=args.scope,
            records=records,
            heur_preds=heur_preds,
            show_errors=args.show_errors,
        )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
