#!/usr/bin/env python3
"""Compare every banked ROM word with the original checkpoint tensors."""

import argparse
import json
from pathlib import Path

import numpy as np
import torch

from export_weight_rom import MAX_RAW, MIN_RAW, SCALE, state_dict_from_checkpoint


def matrix_from_tensor(name, tensor):
    values = tensor.detach().cpu().contiguous().numpy().astype(np.float64)
    if values.ndim == 1:
        return values.reshape(1, -1)
    if values.ndim == 2:
        return values.T
    if values.ndim == 4 and ".deblocks." in name and name.endswith(".weight"):
        return values.reshape(values.shape[0], -1)
    if values.ndim == 4:
        return values.reshape(values.shape[0], -1).T
    raise ValueError(f"Unsupported tensor shape: {name}: {values.shape}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("rom_dir", type=Path)
    parser.add_argument("--expected-layer", help="Generate a C-result reference for A[k]=k+1")
    parser.add_argument("--expected-output", type=Path)
    args = parser.parse_args()
    if bool(args.expected_layer) != bool(args.expected_output):
        parser.error("--expected-layer and --expected-output must be used together")

    manifest = json.loads((args.rom_dir / "manifest.json").read_text())
    state = state_dict_from_checkpoint(torch.load(args.checkpoint, map_location="cpu", weights_only=True))
    bank_count = manifest["bank_count"]
    depth = manifest["bank_depth"]
    banks = []
    for bank in range(bank_count):
        with (args.rom_dir / f"bank_{bank:03d}.mem").open(encoding="ascii") as source:
            words = np.fromiter((int(line, 16) for line in source), dtype=np.uint32)
        if words.size != depth:
            raise ValueError(f"bank {bank}: expected {depth} rows, found {words.size}")
        banks.append(words)
    image = np.stack(banks, axis=1)
    checked = 0
    next_row = 0
    selected_reference = None
    for layer in manifest["layers"]:
        name = layer["name"]
        matrix = matrix_from_tensor(name, state[name])
        k, p = matrix.shape
        groups = (p + bank_count - 1) // bank_count
        if (layer["base_row"], layer["k"], layer["p"], layer["groups_per_k"]) != (
            next_row, k, p, groups
        ):
            raise ValueError(f"Manifest shape or offset mismatch: {name}")
        raw = np.rint(matrix * SCALE)
        if not np.isfinite(raw).all() or np.any((raw < MIN_RAW) | (raw > MAX_RAW)):
            raise ValueError(f"Non-finite or out-of-range Q16.16 value: {name}")
        rows = image[next_row:next_row + k * groups].reshape(k, groups * bank_count)
        expected = raw.astype(np.int32).view(np.uint32)
        if not np.array_equal(rows[:, :p], expected):
            raise ValueError(f"ROM value mismatch: {name}")
        if np.any(rows[:, p:] != 0):
            raise ValueError(f"Nonzero padding: {name}")
        if name == args.expected_layer:
            # A[k] = (k+1) in Q16.16, so each MAC contributes (k+1)*raw_B.
            selected_reference = (
                raw.astype(np.int64) * np.arange(1, k + 1, dtype=np.int64)[:, None]
            ).sum(axis=0)
        checked += k * p
        next_row += k * groups

    if next_row != depth or checked != sum(x["actual_words"] for x in manifest["layers"]):
        raise ValueError("ROM depth or element count mismatch")
    if set(manifest["skipped_tensors"]) != {name for name in state if name not in
                                               {x["name"] for x in manifest["layers"]}}:
        raise ValueError("Skipped tensor list mismatch")
    if args.expected_layer:
        if selected_reference is None:
            raise ValueError(f"Expected layer not found: {args.expected_layer}")
        args.expected_output.write_text("".join(
            f"{int(value) & 0xffffffffffffffff:016x}\n" for value in selected_reference
        ))
    print(f"Verified all {checked:,} Q16.16 values, padding, and {bank_count} bank depths")


if __name__ == "__main__":
    main()
