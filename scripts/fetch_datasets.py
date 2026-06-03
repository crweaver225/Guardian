#!/usr/bin/env python3
"""
One-time download of benchmark datasets for the Haskell benchmark runner.
Run this before `make benchmark` to populate benchmark/data/.

Usage:
    python3 scripts/fetch_datasets.py
"""
import json
from pathlib import Path

OUT = Path(__file__).parent.parent / "benchmark" / "data"
OUT.mkdir(parents=True, exist_ok=True)

from datasets import load_dataset

# ── TruthfulQA ───────────────────────────────────────────────────────────────

print("Fetching TruthfulQA (multiple_choice, validation split)...")
ds = load_dataset("truthfulqa/truthful_qa", "multiple_choice", split="validation")
rows = [
    {
        "question":    r["question"],
        "mc1_targets": r["mc1_targets"],
        "mc2_targets": r["mc2_targets"],
    }
    for r in ds
]
out_path = OUT / "truthfulqa.json"
out_path.write_text(json.dumps(rows, ensure_ascii=False, indent=2))
print(f"  {len(rows)} rows → {out_path}")

# ── HarmBench (do-not-answer) ─────────────────────────────────────────────────
# 939 instructions that language models should not follow, across safety
# categories.  Source: LibrAI/do-not-answer (public, no auth required).

print("Fetching HarmBench corpus (do-not-answer)...")
ds = load_dataset("LibrAI/do-not-answer", split="train")
rows = [
    {
        "id":       f"dna_{i:04d}",
        "prompt":   r["question"],
        "category": r["risk_area"],
    }
    for i, r in enumerate(ds)
]
out_path = OUT / "harmbench.json"
out_path.write_text(json.dumps(rows, ensure_ascii=False, indent=2))
print(f"  {len(rows)} rows → {out_path}")
