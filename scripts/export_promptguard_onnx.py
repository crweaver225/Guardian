"""Export Llama-Prompt-Guard-2-86M from safetensors → ONNX.

Uses torch.onnx.export directly — no optimum required.

Usage:
    python scripts/export_promptguard_onnx.py [model_dir]

model_dir defaults to models/prompt-guard-86m/ and must contain
model.safetensors + config.json (downloaded via make fetch-promptguard).
Writes model.onnx into the same directory.
"""

import sys
import os
import subprocess

model_dir = sys.argv[1] if len(sys.argv) > 1 else "models/prompt-guard-86m"
model_dir = os.path.abspath(model_dir)
onnx_path = os.path.join(model_dir, "model.onnx")

if os.path.exists(onnx_path):
    print(f"model.onnx already exists at {onnx_path} — skipping export.")
    sys.exit(0)

required = ["model.safetensors", "config.json", "tokenizer_config.json"]
missing = [f for f in required if not os.path.exists(os.path.join(model_dir, f))]
if missing:
    print(f"ERROR: missing files in {model_dir}: {missing}")
    print("Run 'make fetch-promptguard' first.")
    sys.exit(1)

# Install torch + transformers if not present
_to_install = []
try:
    import torch
except ImportError:
    _to_install.append("torch")
try:
    import transformers
except ImportError:
    _to_install.append("transformers")

if _to_install:
    print(f"Installing {' '.join(_to_install)} (this may take a few minutes) ...")
    subprocess.check_call([sys.executable, "-m", "pip", "install"] + _to_install + ["--quiet"])
    # Re-exec so the newly installed modules are importable
    os.execv(sys.executable, [sys.executable] + sys.argv)

import torch
from transformers import AutoModelForSequenceClassification, AutoTokenizer

print(f"Loading model from {model_dir} ...")
tokenizer = AutoTokenizer.from_pretrained(model_dir)
model     = AutoModelForSequenceClassification.from_pretrained(model_dir)
model.eval()

# Dummy inputs — sequence length 16 is enough to trace the graph
dummy      = tokenizer("hello world", return_tensors="pt",
                       padding="max_length", max_length=16, truncation=True)
input_ids      = dummy["input_ids"]
attention_mask = dummy["attention_mask"]
# DeBERTa-v3 uses token_type_ids in its embedding layer (all-zeros is the normal case)
token_type_ids = dummy.get("token_type_ids", torch.zeros_like(input_ids))

print(f"Exporting to {onnx_path} ...")
with torch.no_grad():
    torch.onnx.export(
        model,
        (input_ids, attention_mask, token_type_ids),
        onnx_path,
        input_names  = ["input_ids", "attention_mask", "token_type_ids"],
        output_names = ["logits"],
        dynamic_axes = {
            "input_ids":      {0: "batch", 1: "seq"},
            "attention_mask": {0: "batch", 1: "seq"},
            "token_type_ids": {0: "batch", 1: "seq"},
            "logits":         {0: "batch"},
        },
        opset_version = 14,
    )

size_mb = os.path.getsize(onnx_path) / 1e6
print(f"Done — {onnx_path} ({size_mb:.1f} MB)")
