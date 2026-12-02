#!/usr/bin/env python3
"""Pack checkpoint float tensors as K x ceil(P/banks) x banks Q16.16 ROM rows."""

import argparse
import json
import re
from pathlib import Path

import numpy as np
import torch

from export_weight_rom import MAX_RAW, MIN_RAW, SCALE, state_dict_from_checkpoint


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("output_dir", type=Path)
    parser.add_argument("--banks", type=int, default=128, help="Match the systolic array N")
    parser.add_argument("--tensor", action="append", help="Exact floating-tensor key; repeat to select layers")
    args = parser.parse_args()
    if args.banks < 1:
        parser.error("--banks must be positive")

    state = state_dict_from_checkpoint(torch.load(args.checkpoint, map_location="cpu", weights_only=True))
    if args.tensor:
        missing = set(args.tensor) - set(state)
        if missing:
            parser.error(f"Unknown tensor(s): {', '.join(sorted(missing))}")
        names = args.tensor
    else:
        names = [name for name, value in state.items() if value.is_floating_point()]
    skipped_tensors = [name for name in state if name not in names]

    layers = []
    rows = []
    for name in names:
        tensor = state[name]
        if not tensor.is_floating_point() or tensor.ndim not in (1, 2, 4):
            parser.error(f"{name}: expected a 1D, 2D, or 4D floating tensor")
        source = tensor.detach().cpu().contiguous().numpy().astype(np.float64)
        if source.ndim == 1:
            b = source.reshape(1, -1)
            transform = "vector: K=1, P=length"
        elif source.ndim == 2:
            b = source.T
            transform = "Linear OI to B[I,O]"
        elif ".deblocks." in name and name.endswith(".weight"):
            b = source.reshape(source.shape[0], -1)
            transform = "ConvTranspose2d IOHW to B[I,O*H*W]; scatter output required"
        else:
            b = source.reshape(source.shape[0], -1).T
            transform = "Conv2d OIHW to B[I*H*W,O]"
        k, p = b.shape
        groups = (p + args.banks - 1) // args.banks
        padded = np.zeros((k, groups * args.banks), dtype=np.float64)
        padded[:, :p] = b
        raw = np.rint(padded * SCALE)
        if not np.isfinite(raw).all() or np.any((raw < MIN_RAW) | (raw > MAX_RAW)):
            parser.error(f"{name} has non-finite or out-of-range Q16.16 values")
        base = sum(layer["bank_rows"] for layer in layers)
        layers.append({
            "name": name,
            "source_shape": list(tensor.shape),
            "transform": transform,
            "k": k,
            "p": p,
            "groups_per_k": groups,
            "base_row": base,
            "bank_rows": k * groups,
            "actual_words": k * p,
            "stored_words": k * groups * args.banks,
        })
        rows.append(raw.astype(np.int32).reshape(k * groups, args.banks))

    if not layers:
        parser.error("No supported weights found")
    data = np.concatenate(rows, axis=0)
    args.output_dir.mkdir(parents=True, exist_ok=True)
    for bank in range(args.banks):
        path = args.output_dir / f"bank_{bank:03d}.mem"
        with path.open("w", encoding="ascii") as output:
            for word in data[:, bank].view(np.uint32):
                output.write(f"{int(word):08x}\n")

    manifest = {
        "source": args.checkpoint.name,
        "format": "signed Q16.16; one 32-bit hex word per line per bank",
        "rounding": "nearest integer, ties to even (numpy.rint)",
        "layout": "B[k,p], padded to bank count; bank=p%N, row=base+k*groups+p//N",
        "bank_count": args.banks,
        "bank_depth": int(data.shape[0]),
        "stored_words": int(data.size),
        "stored_bytes": int(data.size * 4),
        "skipped_tensors": skipped_tensors,
        "layers": layers,
    }
    prefix = str((args.output_dir / "bank").resolve())
    config = (
        "`ifndef LAYMO_WEIGHT_ROM_CONFIG_SVH\n"
        "`define LAYMO_WEIGHT_ROM_CONFIG_SVH\n"
        f"`define LAYMO_ROM_BANKS {args.banks}\n"
        f"`define LAYMO_ROM_DEPTH {data.shape[0]}\n"
        f"`define LAYMO_ROM_MAX_K {max(layer['k'] for layer in layers)}\n"
        f"`define LAYMO_ROM_MAX_P {max(layer['p'] for layer in layers)}\n"
        f"`define LAYMO_ROM_PREFIX {json.dumps(prefix)}\n"
        "`endif\n"
    )
    (args.output_dir / "weight_rom_config.svh").write_text(config)
    addr_w = max(1, (int(data.shape[0]) - 1).bit_length())
    image = [
        "`timescale 1ns/1ps",
        "// Generated ROM image; regenerate from the checkpoint, do not hand-edit.",
        "module laymo_weight_rom_image (",
        "    input logic clk,",
        "    input logic read_enable,",
        f"    input logic [{addr_w - 1}:0] read_address,",
        f"    output logic signed [31:0] read_data [{args.banks}]",
        ");",
    ]
    for bank in range(args.banks):
        file_name = json.dumps(str((args.output_dir / f"bank_{bank:03d}.mem").resolve()))
        image.extend((
            f"    logic [31:0] words_{bank} [0:{data.shape[0] - 1}];",
            f"    initial $readmemh({file_name}, words_{bank});",
            "    always_ff @(posedge clk) begin",
            f"        if (read_enable) read_data[{bank}] <= $signed(words_{bank}[read_address]);",
            "    end",
        ))
    image.append("endmodule")
    (args.output_dir / "laymo_weight_rom_image.sv").write_text("\n".join(image) + "\n")
    header = [
        "#ifndef LAYMO_WEIGHT_ROM_MAP_H",
        "#define LAYMO_WEIGHT_ROM_MAP_H",
        "/* Generated from the checkpoint; pass BASE_ROW and GROUPS_PER_K to laymo_set_rom(). */",
    ]
    seen_symbols = set()
    for layer in layers:
        symbol = re.sub(r"[^A-Z0-9]+", "_", layer["name"].upper()).strip("_")
        if symbol in seen_symbols:
            parser.error(f"C symbol collision for {layer['name']}")
        seen_symbols.add(symbol)
        layer["c_symbol"] = "LAYMO_ROM_" + symbol
        for suffix, key in (("BASE_ROW", "base_row"), ("GROUPS_PER_K", "groups_per_k"),
                            ("K", "k"), ("P", "p")):
            header.append(f"#define {layer['c_symbol']}_{suffix} {layer[key]}u")
    header.append("#endif")
    (args.output_dir / "weight_rom_map.h").write_text("\n".join(header) + "\n")
    (args.output_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"Exported {len(layers)} layers into {args.banks} banks x {data.shape[0]:,} rows")
    print(f"ROM data: {data.size * 4:,} bytes; see {args.output_dir / 'manifest.json'}")


if __name__ == "__main__":
    main()
