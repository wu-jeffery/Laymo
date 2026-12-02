# PointPillars weights in a Q16.16 ROM

This page describes the original single-port export. The integrated
[banked weight stream](banked-weight-rom.md) now generates parallel ROM banks
and feeds GEMM directly.

The checkpoint `/Users/jefferywu/Downloads/pointpillar_7728.pth` contains a
`model_state` dictionary. It has 106 floating-point tensors with 4,840,904
values and 21 integer training counters. The counters are omitted from the
inference ROM. These floating tensors include parameters and BatchNorm
running statistics.

| Item | Size |
| --- | ---: |
| Q16.16 values | 4,840,904 |
| Bits in a 32-bit-wide ROM | 154,908,928 bits |
| Binary storage | 19,363,616 bytes = 18.47 MiB |
| Parameters (`weight` and `bias`) alone | 4,834,888 words = 19,339,552 bytes |
| BatchNorm running statistics | 6,016 words = 24,064 bytes |

The `.mem` text file is larger (43,568,136 bytes) because it uses eight hex
characters plus a newline per word. It describes the same 19,363,616 bytes of
binary ROM content. The existing Laymo external-memory interface assigns an
eight-byte address slot to each 32-bit input; this makes the complete ROM
span 38,727,232 bytes of address space, without doubling its stored bits.

## Export

Use Python with PyTorch and NumPy installed:

```sh
python tools/export_weight_rom.py \
  /Users/jefferywu/Downloads/pointpillar_7728.pth build/weights
```

The exporter loads only tensor state with `torch.load(..., weights_only=True)`.
It writes `build/weights/weights.mem` and `build/weights/manifest.json`.
`build/` is ignored by Git. Each line in the memory file is one 32-bit
two's-complement hex word. For example, `1.5` is `00018000` and `-2.25` is
`fffdc000`. Conversion is `round_to_even(float_value * 65536)`; the exporter
rejects non-finite and out-of-range values rather than silently clipping them.
In this checkpoint, all values fit; 314 nonzero values round to zero.

The manifest lists the original tensor shape, exported shape, word offset,
storage-byte offset, and Laymo external-byte address for each tensor. The
default layout preserves PyTorch's contiguous tensor order. A Conv2d weight
with shape `[O,I,H,W]` is therefore stored output-channel first.

## Make a GEMM-ready B matrix

Laymo's `LOAD_B` reads a row-major B matrix with shape `[K,P]`. A PyTorch
Linear or Conv2d weight is output-channel first: `[O,K]` or `[O,I,H,W]`.
Select one layer and transpose its flattened weights for `LOAD_B`:

```sh
python tools/export_weight_rom.py \
  /Users/jefferywu/Downloads/pointpillar_7728.pth build/weights-pfn-gemm \
  --tensor vfe.pfn_layers.0.linear.weight --gemm-b
```

This first layer becomes `B[10,64]`: 640 words or 2,560 ROM bytes. Word
`k*64+p` holds the weight originally at PyTorch `weight[p,k]`. For a Conv2d
filter, `K=I*H*W` and `P=O`, with the flattened `I,H,W` order in K. This
option assumes Conv2d's OIHW layout; ConvTranspose2d uses a different
layout and needs a separate transform.

With this selected-layer image at ROM base byte address `ROM_BASE`, configure
`LOAD_B` with `k=10`, `p=64`, `ext_addr=ROM_BASE`, and
`ext_stride_bytes=64*8=512`. The current loader then requests byte address
`ROM_BASE + (k*64+p)*8` for `B[k][p]`. Its ROM index is
`(request_address - ROM_BASE) >> 3`.

## Original one-port RTL example

[`weight_rom.sv`](../rtl/weight_rom.sv) is a synchronous, one-read-port ROM:

```systemverilog
weight_rom #(
    .DEPTH(640),
    .MEM_FILE("build/weights-pfn-gemm/weights.mem")
) pfn_weights (
    .clk(clk),
    .read_enable(accepted_rom_read),
    .read_address(rom_word_index),
    .read_data(rom_read_data)
);
```

For this standalone example, a surrounding memory controller would select this ROM for its mapped
address range, accept only reads there, and register `mem_rsp_valid` when it
accepts a ROM read. The registered ROM data and response-valid bit then reach
[`laymo_accelerator`](../rtl/laymo_accelerator.sv) together one cycle later.
Other addresses still need RAM for input activations and C results. The
legacy accelerator load path issues scalar loads; this one-port ROM does not provide
parallel weights to all 128 columns or execute the complete PointPillars
network.

`$readmemh` initializes the simulated ROM and is supported by FPGA synthesis
flows that infer initialized memories. For an ASIC mask ROM, use the same
generated words as input to the foundry ROM compiler and replace this
inferred array with the compiled macro. A 155-Mbit on-chip ROM is substantial;
whether it fits in FPGA block memory depends on the selected device. External
flash/DRAM or smaller per-layer ROMs may be more practical.

Run `make test-weight-rom` to verify signed data and the synchronous read
behavior with Verilator.
