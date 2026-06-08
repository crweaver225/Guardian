#!/usr/bin/env python3
"""
Calculate the optimal N_GPU_LAYERS for a GGUF model given available VRAM.

Reads the block count directly from the GGUF file header, queries nvidia-smi
for free VRAM, and prints the recommended value to stdout.

  -1  = all layers on GPU (model fits entirely)
   0  = CPU only
   N  = N layers on GPU, rest on CPU

Usage:
    python3 scripts/auto_gpu_layers.py MODEL_PATH [--overhead-mb N]
"""

import argparse
import os
import struct
import subprocess
import sys

GGUF_MAGIC = b'GGUF'

# GGUF KV value type → fixed byte size, or -1 for variable-length
_VALUE_SIZES = {
    0: 1,   # UINT8
    1: 1,   # INT8
    2: 2,   # UINT16
    3: 2,   # INT16
    4: 4,   # UINT32
    5: 4,   # INT32
    6: 4,   # FLOAT32
    7: 1,   # BOOL
    8: -1,  # STRING  (variable)
    9: -1,  # ARRAY   (variable)
    10: 8,  # UINT64
    11: 8,  # INT64
    12: 8,  # FLOAT64
}

def _is_block_count_key(key):
    """True for any '<arch>.block_count' key regardless of architecture."""
    return key.endswith('.block_count')


def _read_string(f):
    length = struct.unpack('<Q', f.read(8))[0]
    return f.read(length).decode('utf-8', errors='replace')


def _skip_value(f, val_type):
    size = _VALUE_SIZES.get(val_type)
    if size is None:
        raise ValueError(f'Unknown GGUF value type: {val_type}')
    if size > 0:
        f.read(size)
    elif val_type == 8:  # STRING
        f.read(struct.unpack('<Q', f.read(8))[0])
    elif val_type == 9:  # ARRAY
        elem_type = struct.unpack('<I', f.read(4))[0]
        count = struct.unpack('<Q', f.read(8))[0]
        for _ in range(count):
            _skip_value(f, elem_type)


def _read_uint(f, val_type):
    """Read a numeric KV value as a Python int, or None for other types."""
    if val_type in (4, 5):    # UINT32 / INT32
        return struct.unpack('<I' if val_type == 4 else '<i', f.read(4))[0]
    if val_type in (10, 11):  # UINT64 / INT64
        return struct.unpack('<Q' if val_type == 10 else '<q', f.read(8))[0]
    _skip_value(f, val_type)
    return None


def get_block_count(model_path):
    """Return the number of transformer layers in a GGUF file, or None."""
    try:
        with open(model_path, 'rb') as f:
            if f.read(4) != GGUF_MAGIC:
                return None
            _version = struct.unpack('<I', f.read(4))[0]
            _n_tensors = struct.unpack('<Q', f.read(8))[0]
            n_kv = struct.unpack('<Q', f.read(8))[0]

            for _ in range(n_kv):
                key = _read_string(f)
                val_type = struct.unpack('<I', f.read(4))[0]
                if _is_block_count_key(key):
                    val = _read_uint(f, val_type)
                    if val is not None:
                        return int(val)
                else:
                    _skip_value(f, val_type)
    except Exception:
        pass
    return None


def get_free_vram_mb():
    """Return free VRAM in MiB on device 0, or None if no GPU is found."""
    try:
        out = subprocess.check_output(
            ['nvidia-smi', '--query-gpu=memory.free', '--format=csv,noheader,nounits'],
            stderr=subprocess.DEVNULL, text=True
        )
        return int(out.strip().splitlines()[0].strip())
    except Exception:
        return None


def compute_layers(model_path, overhead_mb):
    model_size_mb = os.path.getsize(model_path) // (1024 * 1024)
    block_count   = get_block_count(model_path)
    free_vram_mb  = get_free_vram_mb()

    if free_vram_mb is None:
        return 0, 'no GPU detected'

    usable = free_vram_mb - overhead_mb
    if usable <= 0:
        return 0, f'not enough VRAM (free={free_vram_mb}MB, overhead={overhead_mb}MB)'

    if usable >= model_size_mb:
        return -1, f'model fits entirely ({model_size_mb}MB < {usable}MB usable)'

    if block_count is None:
        return 0, 'could not read block_count from GGUF (CPU fallback)'

    # Scale by the fraction of the model that fits, with a 5 % safety margin.
    layers = int(block_count * usable / model_size_mb * 0.95)
    layers = max(0, min(layers, block_count))
    pct = layers * 100 // block_count
    return layers, (f'{layers}/{block_count} layers on GPU ({pct}% of model) — '
                    f'{usable}MB usable, {model_size_mb}MB model')


def main():
    parser = argparse.ArgumentParser(
        description='Calculate optimal N_GPU_LAYERS for a GGUF model')
    parser.add_argument('model_path', help='Path to the GGUF model file')
    parser.add_argument('--overhead-mb', type=int, default=700, metavar='N',
                        help='VRAM to reserve for main model KV cache + compute '
                             '(default: 700)')
    parser.add_argument('--guard-model', metavar='PATH', default=None,
                        help='Guard model path; when set, reserves extra VRAM '
                             'for its compute buffers even at 0 GPU layers')
    parser.add_argument('--verbose', action='store_true',
                        help='Print reasoning to stderr')
    args = parser.parse_args()

    if not os.path.exists(args.model_path):
        if args.verbose:
            print(f'Model not found: {args.model_path}', file=sys.stderr)
        print(0)
        return

    overhead = args.overhead_mb

    # Even with GUARD_GPU_LAYERS=0 the guard model's compute graph allocates
    # VRAM for intermediate buffers (~750 MB observed for an 8B model at
    # N_CTX=4096).  Reserve 900 MB to be safe.
    if args.guard_model and os.path.exists(args.guard_model):
        overhead += 900
        if args.verbose:
            print(f'  guard model present → +900MB overhead', file=sys.stderr)

    layers, reason = compute_layers(args.model_path, overhead)
    if args.verbose:
        print(f'N_GPU_LAYERS={layers}  ({reason})', file=sys.stderr)
    print(layers)


if __name__ == '__main__':
    main()
