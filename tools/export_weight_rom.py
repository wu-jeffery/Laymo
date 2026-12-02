#!/usr/bin/env python3
"""Export a PyTorch state_dict as signed 32-bit Q16.16 $readmemh words."""

import argparse
import json
from pathlib import Path

import numpy as np
import torch


SCALE = 1 << 16
MIN_RAW = -(1 << 31)
MAX_RAW = (1 << 31) - 1


def state_dict_from_checkpoint(checkpoint):
    if isinstance(checkpoint, dict):
        for name in ("model_state", "state_dict", "model_state_dict"):
            if name in checkpoint and isinstance(checkpoint[name], dict):
                return checkpoint[name]
        if checkpoint and all(isinstance(value, torch.Tensor) for value in checkpoint.values()):
            return checkpoint
    raise ValueError("No tensor state_dict found in checkpoint")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("output_dir", type=Path)
    parser.add_argument("--tensor", action="append", help="Exact state_dict key; repeat to select more than one")
    parser.add_argument("--gemm-b", action="store_true",
                        help="Export one Linear/Conv2d OIHW weight as row-major B[K,P]")
    args = parser.parse_args()

    checkpoint = torch.load(args.checkpoint, map_location="cpu", weights_only=True)
    state = state_dict_from_checkpoint(checkpoint)
    if args.tensor:
        missing = set(args.tensor) - set(state)
        if missing:
            parser.error(f"Unknown tensor(s): {', '.join(sorted(missing))}")
        selected = [(name, state[name]) for name in args.tensor]
    else:
        selected = [(name, value) for name, value in state.items() if value.is_floating_point()]
    if args.gemm_b and (len(selected) != 1 or not args.tensor):
        parser.error("--gemm-b requires exactly one --tensor key")

    # Validate all values before creating output files. Fail rather than silently saturate.
    quantized = []
    for name, tensor in selected:
        if not tensor.is_floating_point():
            parser.error(f"{name} is {tensor.dtype}, not a floating-point tensor")
        if args.gemm_b and tensor.ndim not in (2, 4):
            parser.error(f"{name} must be a 2D Linear or 4D Conv2d OIHW weight")
        values = tensor.detach().cpu().contiguous().numpy().astype(np.float64)
        if args.gemm_b:
            values = values.reshape(values.shape[0], -1).T.copy()
        raw = np.rint(values * SCALE)
        if not np.isfinite(raw).all() or np.any((raw < MIN_RAW) | (raw > MAX_RAW)):
            parser.error(f"{name} has non-finite or out-of-range Q16.16 values")
        quantized.append((name, tensor, values, raw.astype(np.int32)))

    args.output_dir.mkdir(parents=True, exist_ok=True)
    memory_file = args.output_dir / "weights.mem"
    layers = []
    offset = 0
    total_zeroed = 0
    with memory_file.open("w", encoding="ascii") as output:
        for name, tensor, values, raw in quantized:
            flat = raw.reshape(-1)
            for word in flat.view(np.uint32):
                output.write(f"{int(word):08x}\n")
            zeroed = int(np.count_nonzero((raw == 0) & (values != 0)))
            total_zeroed += zeroed
            layers.append({
                "name": name,
                "source_shape": list(tensor.shape),
                "shape": list(values.shape),
                "source_dtype": str(tensor.dtype),
                "word_offset": offset,
                "words": int(flat.size),
                "storage_byte_offset": offset * 4,
                "laymo_external_byte_address": offset * 8,
                "rounded_to_zero": zeroed,
            })
            offset += flat.size

    manifest = {
        "source": args.checkpoint.name,
        "format": "signed Q16.16, 32-bit two's-complement hex, one word per line",
        "rounding": "nearest integer, ties to even (numpy.rint)",
        "layout": ("row-major GEMM B[K,P] from a Linear/Conv2d OIHW tensor" if args.gemm_b
                   else "PyTorch contiguous C order; convolution weights remain as stored"),
        "memory_file": memory_file.name,
        "total_words": int(offset),
        "total_bits": int(offset * 32),
        "total_storage_bytes": int(offset * 4),
        "total_laymo_external_address_bytes": int(offset * 8),
        "total_rounded_to_zero": total_zeroed,
        "tensors": layers,
    }
    (args.output_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"Exported {len(layers)} tensors, {offset:,} words, {offset * 4:,} ROM bytes")
    print(f"{total_zeroed:,} nonzero values rounded to zero; see {args.output_dir / 'manifest.json'}")


if __name__ == "__main__":
    main()
