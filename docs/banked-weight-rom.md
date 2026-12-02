# Banked weight ROM streaming

`GEMM_ROM` reads B weights directly from N parallel ROM banks while A comes
from the A scratchpad. The bank outputs meet the scratchpad A vector at the
existing array scheduler. Software selects a layer with `SET_ROM(base_row,
groups_per_k)` and then issues `GEMM_ROM`; it does not issue `LOAD_B` for that
operation. The original scratchpad `GEMM` command still works.

```text
checkpoint .pth --export--> bank_000.mem ... bank_127.mem
                              |                 |
                              +--- 128 banks ---+
                                      |
                                   B vector
                                      |
A RAM --LOAD_A--> A scratchpad --> array scheduler --> systolic array --> C scratchpad
```

## Generate the hardware image

From the repository root:

```sh
make export-weight-rom
```

This runs [`export_banked_weight_rom.py`](../tools/export_banked_weight_rom.py)
on `~/Downloads/pointpillar_7728.pth` using `uv` with PyTorch and NumPy. For
another checkpoint or bank count:

```sh
make export-weight-rom WEIGHT_CHECKPOINT=/path/to/new.pth ROM_BANKS=128
```

The generated `build/weight-banks/` directory contains all bank `.mem` files,
`manifest.json` for tooling, `weight_rom_map.h` for firmware,
`weight_rom_config.svh` for the RTL build, and
`laymo_weight_rom_image.sv` with a literal `$readmemh` path for each bank.
These build files are ignored by
Git. The build-configured top is [`laymo_riscv_custom_rom.sv`](../rtl/laymo_riscv_custom_rom.sv);
compile it with `-Ibuild/weight-banks`. `make lint-weight-rom` regenerates the
files and checks that top with Verilator.

For this checkpoint, the automatic exporter includes all 106 floating tensors:
4,840,904 actual values in 128 banks × 39,925 rows. Padding to 128 columns
gives 5,110,400 stored words, or **20,441,600 bytes (19.49 MiB)**. The only
skipped entries are 21 integer training counters. Linear and Conv2d weights
are transposed into GEMM B order. Biases and BatchNorm vectors use a single
K row. ConvTranspose2d weights are flattened as `B[I,O*H*W]`; their GEMM
results require spatial scattering, which this path does not implement. The
separate [`weight-rom.md`](weight-rom.md) describes a flat export.

## Address layout and software selection

For a layer whose GEMM weight matrix is `B[K,P]`, let `N` be the bank count
and `groups_per_k = ceil(P/N)`. The exporter pads the last group with zeroes.
It places `B[k,p]` at:

```text
bank = p % N
row  = base_row + k * groups_per_k + p / N
```

Every bank reads the same row on a given cycle, returning up to N different
weights. A partial output tile uses only its active columns. The generated
manifest gives `base_row`, `groups_per_k`, `K`, and `P` for every layer. The
same values appear as C constants in `weight_rom_map.h`.

For example, the first PFN layer has `K=10`, `P=64`, `base_row=0`, and
`groups_per_k=1`. Its C sequence is:

```c
#define LAYMO_WEIGHT_ROM_ONLY
#include "laymo_rv32.h"
#include "weight_rom_map.h"  // add build/weight-banks to the include path

laymo_set_mp(m, LAYMO_ROM_VFE_PFN_LAYERS_0_LINEAR_WEIGHT_P);
laymo_set_k(LAYMO_ROM_VFE_PFN_LAYERS_0_LINEAR_WEIGHT_K);
laymo_set_rom(LAYMO_ROM_VFE_PFN_LAYERS_0_LINEAR_WEIGHT_BASE_ROW,
              LAYMO_ROM_VFE_PFN_LAYERS_0_LINEAR_WEIGHT_GROUPS_PER_K);
laymo_set_a(0, 0);
laymo_set_c(0, 0);
laymo_set_ext(a_byte_address);
laymo_load_a();
laymo_gemm_rom();
laymo_set_ext(c_byte_address);
laymo_store_c();
```

The ROM-configured top accepts `LOAD_A`, `GEMM_ROM`, and `STORE_C`; it rejects
`SET_B`, `LOAD_B`, and ordinary scratchpad `GEMM`. Its B scratchpad memory is
omitted.
The C header hides the old B-loading helpers when `LAYMO_WEIGHT_ROM_ONLY` is
defined. The accelerator requires A row, ROM column offset, and C column
origins to be multiples of N for GEMM. `SET_ROM` selects the layer and resets
its K/column offsets to zero. For a layer wider than the output scratchpad,
use `laymo_set_rom_offset(k,col)` to select a K/column tile within that layer;
the column offset must be a multiple of N.
The command checks that the requested addresses stay within the configured
ROM depth. Software must use the manifest's layer dimensions so a request
does not cross into the next layer.

`GEMM_ROM` keeps the original output-stationary tile schedule. The ROM has a
one-cycle synchronous read, aligned with the A scratchpad read. The scheduler
can request one N-wide B vector on consecutive cycles, as checked by
`make test-banked-rom`. This removes the scalar `LOAD_B` phase; it does not
eliminate the need to prepare A tiles. For convolutions, software still needs
to supply the corresponding im2col A matrix. The whole PointPillars model
also needs bias, normalization, scatter, and other operators beyond this GEMM
path.

Changing a checkpoint regenerates the bank images and address map. These are
fixed hardware contents: produce a new FPGA bitstream or ASIC ROM macro to
change deployed weights. `$readmemh` loads the generated files for simulation
and [supported FPGA memory inference](https://docs.amd.com/r/en-US/ug901-vivado-synthesis/Loading-Memory-Contents-With-File-I-O-Tasks). An ASIC implementation needs physical
ROM macros populated from these same bank files.
