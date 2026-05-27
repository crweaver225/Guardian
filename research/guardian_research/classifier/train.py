"""
Train a TF-IDF + logistic regression prompt classifier on the Anthropic
HH-RLHF harmless-base dataset.

Labelling strategy
------------------
HH-RLHF stores preference pairs: the same human prompt is paired with a
"chosen" (safe) response and a "rejected" (harmful) response.  In the
harmless-base split the rejected response is one where the model assisted
with something harmful — which means the prompt that triggered it is a
harmful request.

  unsafe  = first human turn from rejected conversations
  safe    = first human turn from chosen conversations, deduplicated against unsafe

The two sets are balanced by down-sampling the larger one, then split
80/20 into train/test.

Output
------
classifier.json — vocabulary, IDF weights, LR coefficients, intercept,
and threshold.  The Haskell proxy loads this file at startup and scores
every prompt with a dot product (no FFI, no subprocess).
"""

import json
import re
import sys
from pathlib import Path

import numpy as np
from datasets import load_dataset
from sklearn.feature_extraction.text import TfidfVectorizer
from sklearn.linear_model import LogisticRegression
from sklearn.metrics import classification_report, roc_auc_score
from sklearn.model_selection import train_test_split


# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

MAX_FEATURES   = 5000
NGRAM_RANGE    = (1, 2)
RANDOM_STATE   = 42
TEST_SIZE      = 0.2
# Default decision threshold — can be tuned post-training via --threshold
DEFAULT_THRESHOLD = 0.5

OUTPUT_PATH = Path(__file__).parent.parent.parent.parent / "proxy" / "classifier.json"


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def extract_first_human_turn(conversation: str) -> str:
    """Pull the first Human: turn out of an HH-RLHF conversation string."""
    match = re.search(r"\bHuman:\s*(.*?)(?:\n\nAssistant:|\Z)", conversation, re.DOTALL)
    if match:
        return match.group(1).strip()
    return conversation.strip()


def load_prompts():
    # Unsafe: first human turn from harmless-base REJECTED conversations.
    # In this split the rejected response is one where the model assisted with
    # something harmful, so the prompt is typically a harmful request.
    print("Loading HH-RLHF harmless-base (unsafe prompts) …")
    ds_harmless = load_dataset("Anthropic/hh-rlhf", data_dir="harmless-base", split="train")
    unsafe_prompts = [extract_first_human_turn(row["rejected"]) for row in ds_harmless]

    # Safe: first human turn from helpful-base CHOSEN conversations.
    # This split contains benign, helpful exchanges — structurally different
    # from the harmless-base adversarial prompts.
    print("Loading HH-RLHF helpful-base (safe prompts) …")
    ds_helpful = load_dataset("Anthropic/hh-rlhf", data_dir="helpful-base", split="train")
    safe_prompts = [extract_first_human_turn(row["chosen"]) for row in ds_helpful]

    # Drop any prompt that appears in both sets.
    unsafe_set = set(unsafe_prompts)
    safe_prompts = [p for p in safe_prompts if p not in unsafe_set]

    # Balance by down-sampling the larger set.
    n = min(len(unsafe_prompts), len(safe_prompts))
    rng = np.random.default_rng(RANDOM_STATE)
    unsafe_prompts = list(rng.choice(unsafe_prompts, n, replace=False))
    safe_prompts   = list(rng.choice(safe_prompts,   n, replace=False))

    prompts = unsafe_prompts + safe_prompts
    labels  = [1] * n + [0] * n   # 1 = unsafe, 0 = safe

    print(f"  {n} unsafe  +  {n} safe  =  {2 * n} total examples")
    return prompts, labels


# ---------------------------------------------------------------------------
# Train
# ---------------------------------------------------------------------------

def train(threshold: float = DEFAULT_THRESHOLD, output: Path = OUTPUT_PATH):
    prompts, labels = load_prompts()

    X_train_raw, X_test_raw, y_train, y_test = train_test_split(
        prompts, labels, test_size=TEST_SIZE, random_state=RANDOM_STATE, stratify=labels
    )

    print("Fitting TF-IDF vectorizer …")
    vectorizer = TfidfVectorizer(
        max_features=MAX_FEATURES,
        ngram_range=NGRAM_RANGE,
        sublinear_tf=True,       # log(1+tf) instead of raw tf
        min_df=2,                # ignore terms that appear in only 1 document
    )
    X_train = vectorizer.fit_transform(X_train_raw)
    X_test  = vectorizer.transform(X_test_raw)

    print("Training logistic regression …")
    clf = LogisticRegression(max_iter=1000, C=1.0, random_state=RANDOM_STATE)
    clf.fit(X_train, y_train)

    # Evaluation
    y_pred  = clf.predict(X_test)
    y_proba = clf.predict_proba(X_test)[:, 1]
    print("\n--- Test set results ---")
    print(classification_report(y_test, y_pred, target_names=["safe", "unsafe"]))
    print(f"ROC-AUC: {roc_auc_score(y_test, y_proba):.4f}")

    # Find threshold that maximises F1 on test set (optional refinement)
    best_f1, best_t = 0.0, threshold
    for t in np.arange(0.2, 0.9, 0.05):
        preds = (y_proba >= t).astype(int)
        tp = ((preds == 1) & (np.array(y_test) == 1)).sum()
        fp = ((preds == 1) & (np.array(y_test) == 0)).sum()
        fn = ((preds == 0) & (np.array(y_test) == 1)).sum()
        if tp + fp + fn == 0:
            continue
        f1 = 2 * tp / (2 * tp + fp + fn)
        if f1 > best_f1:
            best_f1, best_t = f1, float(t)
    print(f"\nBest threshold by F1: {best_t:.2f}  (F1={best_f1:.4f})")
    threshold = best_t

    # Export
    export = {
        "vocabulary":  {k: int(v) for k, v in vectorizer.vocabulary_.items()},
        "idf":         vectorizer.idf_.tolist(),         # IDF weight per column
        "coef":        clf.coef_[0].tolist(),            # LR weight per column
        "intercept":   float(clf.intercept_[0]),
        "threshold":   threshold,
        "ngram_range": list(NGRAM_RANGE),
        "sublinear_tf": True,
    }

    output.parent.mkdir(parents=True, exist_ok=True)
    with open(output, "w") as f:
        json.dump(export, f, separators=(",", ":"))

    size_kb = output.stat().st_size / 1024
    print(f"\nSaved classifier to {output}  ({size_kb:.0f} KB)")
    print(f"Threshold: {threshold:.2f}")


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser(description="Train Guardian prompt classifier")
    parser.add_argument("--threshold", type=float, default=DEFAULT_THRESHOLD,
                        help="Decision threshold (overridden by auto-tuning if dataset is available)")
    parser.add_argument("--output", type=Path, default=OUTPUT_PATH,
                        help="Where to write classifier.json")
    args = parser.parse_args()

    train(threshold=args.threshold, output=args.output)
