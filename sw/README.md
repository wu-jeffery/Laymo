# ROM-only Laymo software flow

The ROM-enabled hardware top is [`laymo_riscv_custom_rom.sv`](../rtl/laymo_riscv_custom_rom.sv).
Its weights are fixed when the hardware image is built. Firmware sends A
inputs through `LOAD_A`, selects a weight layer already in the ROM, runs
`GEMM_ROM`, and stores C. It never sends B weight values.

Generate the bank image and the firmware address map from the checkpoint:

```sh
make export-weight-rom
# Or: make export-weight-rom WEIGHT_CHECKPOINT=/path/to/new.pth
```

Add `build/weight-banks` to the firmware include path. Define
`LAYMO_WEIGHT_ROM_ONLY` before including [`laymo_rv32.h`](laymo_rv32.h),
then include the generated `weight_rom_map.h`:

```c
#define LAYMO_WEIGHT_ROM_ONLY
#include "laymo_rv32.h"
#include "weight_rom_map.h"

laymo_set_rom(LAYMO_ROM_VFE_PFN_LAYERS_0_LINEAR_WEIGHT_BASE_ROW,
              LAYMO_ROM_VFE_PFN_LAYERS_0_LINEAR_WEIGHT_GROUPS_PER_K);
laymo_set_mp(m, LAYMO_ROM_VFE_PFN_LAYERS_0_LINEAR_WEIGHT_P);
laymo_set_k(LAYMO_ROM_VFE_PFN_LAYERS_0_LINEAR_WEIGHT_K);
laymo_set_a(0, 0);
laymo_set_c(0, 0);

laymo_set_ext(a_byte_addr);
laymo_set_stride(a_row_bytes);
laymo_load_a();

laymo_gemm_rom();

laymo_set_ext(c_byte_addr);
laymo_set_stride(c_row_bytes);
laymo_store_c();
```

`SET_ROM` selects a layer and resets its K and column offsets to zero. For
layers wider than the output scratchpad, call `laymo_set_rom_offset(k,col)`
before `laymo_gemm_rom()` for each column tile; `col` must be aligned to the
ROM bank count. `m` and `p` are the dimensions of the current output tile.
Software prepares the matching A matrix, including im2col for convolution,
and moves to the next A tile or ROM offset as needed. Each A element is signed
32-bit Q16.16 in the low half of an eight-byte external slot. Each C result
is signed 64-bit Q16.16 in an eight-byte slot.

The ROM-only top rejects `SET_B`, `LOAD_B`, and scratchpad `GEMM`; the header
hides their C helpers when `LAYMO_WEIGHT_ROM_ONLY` is defined. The CPU must
route RV32 `custom-0` instructions to Laymo, wait for `inst_done`, and surface
`inst_error`. The C helpers return `void` because this CPU integration is not
yet in the repository. See the [instruction guide](../docs/laymo-rv32-instruction-guide.md)
and the [banked ROM layout](../docs/banked-weight-rom.md).

Changing the `.pth` file regenerates the ROM image and address map. A deployed
FPGA needs a new bitstream; an ASIC needs new ROM contents at fabrication.
The GEMM path does not by itself execute BatchNorm, bias addition, scatter,
or the rest of PointPillars inference.

To check a new image before building hardware, run `make verify-weight-rom`.
It compares every bank word and padding location against the checkpoint.
`make test-checkpoint-rom` generates a small banked image from the real PFN
layer and checks all 64 GEMM outputs in Verilator. `make test` runs the regular
RTL suite, and `make lint-weight-rom` checks the full generated ROM top.
