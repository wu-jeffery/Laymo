Laymo is a project to build a custom hardware accelerator for LiDAR-based 3D object detection. It aims to process LiDAR point clouds efficiently and produce 3D bounding boxes around objects.

For exporting the PointPillars checkpoint to a Q16.16 memory image and sizing
the weight ROM, see [PointPillars weight ROM](docs/weight-rom.md).

For the integrated 128-bank weight stream, automatic bank generation, and
software ROM selection, see [Banked weight ROM](docs/banked-weight-rom.md).
The ROM-only firmware sequence is in [sw/README.md](sw/README.md).

## Tests

The Q16.16 MAC and systolic-array testbenches are in [`rtl/dv`](rtl/dv). The general [`tb_gemm_engine`](rtl/dv/tb_gemm_engine.sv) bench contains nine quick cases at `N=4` and three cases at `N=128`. Run `make test` for the quick suite, `make test-array` for the standalone 128×128 array, `make test-gemm-128` for a tiled 129×129 by 129×130 GEMM, or `make test-gemm-1000` for the 129×130, 257×513, and 1000×1000 cases on the 128×128 array. Run `make test-riscv-cpp` for a C++ driver that sends custom instruction words into the Verilated RTL. The 1000×1000 case checks every million-element result against a closed-form reference. Each GEMM case reports preload and execution cycles, host runtime, and effective MAC utilization.

## Tiled fixed-point GEMM

[`gemm_engine`](rtl/gemm_engine.sv) computes `C[M,P] = A[M,K] * B[K,P]` with signed 32-bit Q16.16 operands and signed 64-bit Q16.16 wrapping accumulators. Each MAC multiplies into a 64-bit intermediate, then arithmetic-shifts right by 16 before adding to C; negative fractional products round down. Raw input `x` represents `x/65536`, and raw output `y` represents `y/65536`. `N` is the physical array width; `MAX_M`, `MAX_P`, and `MAX_K` set the scratchpad capacities. The requested dimensions must fit those capacities. This path is separate from the experimental FP32 MAC.

The engine uses output-stationary tiles:

1. Scalar or N-lane vector host ports preload A and B into the [`gemm_scratchpad`](rtl/gemm_scratchpad.sv) while `busy` is low. A is banked by row modulo `N`; B and C are banked by column modulo `N`. Each bank serves one lane, allowing one paired A/B vector read per clock and one C row write per clock. Scratchpad reads have one clock of latency.
2. The [`gemm_controller`](rtl/gemm_controller.sv) chooses each output tile, clears the live array, requests K paired vectors from the scratchpad, and waits for computation. The last row and column tiles are masked to their actual sizes.
3. The [`array_scheduler`](rtl/array_scheduler.sv) accepts paired vectors in K order. Its fixed [`skew_buffer`](rtl/skew_buffer.sv) delays A row `r` by `r` clocks and B column `c` by `c` clocks, including invalid bubbles. It reports completion after `tile_rows + tile_cols - 2` clocks from the last accepted pair, when the farthest active PE has consumed it.
4. On completion, the array snapshots all PE accumulators into a shadow result bank. The live array starts the next tile while the shadow bank streams rows through a one-row [`output_row_buffer`](rtl/output_row_buffer.sv) into C scratchpad. The controller waits to take another snapshot if that bank is still occupied. `done` pulses after the final C write. The GEMM engine enables this bank; standalone array instances default to no bank. At `N=128`, the bank adds 1,048,576 result bits (128 KiB) before implementation overhead.

The scratchpad read and write stall inputs exercise backpressure. Host writes are ignored while the engine is busy. The command interface below provides scalar external-memory transfers; tile execution does not overlap with those transfers. The banked RTL defines the logical ports but has not been mapped to a particular SRAM macro.

`make test-gemm-tall` runs `A[53568][576] * B[576][64]` through the same general bench on the 128×128 array. This tall case uses vector preload and no injected stalls, then checks every C value against the closed-form reference. It is a separate target because its scratchpad is much larger than the quick cases.

With overlapped result draining, this tall case takes 322,633 GEMM cycles versus 376,973 before the snapshot bank. Preload cycles are reported separately. The added shadow storage can increase Verilator host runtime; simulated cycle counts and host runtimes should be compared separately.

Each `PERF` line in the GEMM testbench reports `preload_cycles` for host A/B writes, `gemm_cycles` from command start through the final C write, and `overlap_cycles` when a new input vector returns while the prior result snapshot is still draining. `gemm_ms` is host wall time for that execution interval; `case_ms` also includes preload, reference calculation, and result checking. These wall times exclude Verilator compilation and vary by machine. `mac_per_cycle = M*P*K/gemm_cycles`, and `utilization_pct` divides that rate by the physical `N*N` MACs.

## Software command interface

For firmware integration and the complete instruction sequence, see the
**[Laymo RV32 instruction guide](docs/laymo-rv32-instruction-guide.md)**.

[`laymo_accelerator`](rtl/laymo_accelerator.sv) accepts one command at a time through `cmd_valid/cmd_ready`. A command captures dimensions, matrix bases, and an external byte address at acceptance. `cmd_done` pulses when all transfers or GEMM writes finish; `cmd_error` pulses with `cmd_done` for an invalid opcode, out-of-range scratchpad coordinates, or a misaligned external address/stride. The opcodes in [`laymo_command_pkg`](rtl/laymo_command_pkg.sv) are `LOAD_A=1`, `LOAD_B=2`, `GEMM=3`, `STORE_C=4`, and `GEMM_ROM=5`.

| Command | Scratchpad coordinates used | External transfer |
| --- | --- | --- |
| `LOAD_A` | `A[a_row + r][a_k + q]`, `0<=r<m`, `0<=q<k` | Read from `ext_addr + r*stride + 8*q` |
| `LOAD_B` | `B[b_k + q][b_col + c]`, `0<=q<k`, `0<=c<p` | Read from `ext_addr + q*stride + 8*c` |
| `GEMM` | Read the above A/B submatrices; write `C[c_row + r][c_col + c]` | None |
| `GEMM_ROM` | Read A scratchpad and the selected banked ROM layer; write C | No B transfer |
| `STORE_C` | `C[c_row + r][c_col + c]`, `0<=r<m`, `0<=c<p` | Write to `ext_addr + r*stride + 8*c` |

All scratchpad coordinates are elements in the separate A, B, and C regions. `MAX_M`, `MAX_P`, and `MAX_K` bound them; GEMM bases can be unaligned to the array tile size. External addresses and strides are in bytes and must be multiples of eight. A zero stride packs rows with eight bytes per element. Each loaded element uses the low signed 32 bits of an 8-byte external slot as a Q16.16 operand; each store writes one signed 64-bit Q16.16 result. The default external memory port allows one outstanding read request and accepts writes with `mem_req_ready`; a read response arrives later with `mem_rsp_valid`. Scalar requests move one element at a time. Setting `A_VECTOR_READ_ENABLE=1` lets `LOAD_A` gather up to `N` rows per request and write the existing A scratchpad banks in parallel, with a configurable request window and one vector write per cycle. Setting `C_VECTOR_WRITE_ENABLE=1` lets `STORE_C` return up to `N` contiguous results per write. The external controller must support the [vector memory interface](docs/laymo-rv32-instruction-guide.md#banked-load_a-memory-interface).

[`laymo_riscv_custom`](rtl/laymo_riscv_custom.sv) adapts this command port to RV32 `custom-0` instructions (`opcode=0x0b`, `funct3=0`, `rd=x0`). The CPU supplies `inst_word` and register values at `rs1_value/rs2_value`, uses `inst_ready` to issue, and waits for `inst_done`; `inst_error` reports a failed instruction. The adapter exposes `rs1_index` and `rs2_index` for register-file lookup. The processor must route this opcode and stall until completion; Laymo does not yet include a CPU or external-memory controller. [`sw/laymo_rv32.h`](sw/laymo_rv32.h) provides inline functions for a core with that integration.

| `funct7` | Instruction | `rs1_value` | `rs2_value` |
| ---: | --- | --- | --- |
| 0 | Set `m,p` | `m` | `p` |
| 1 | Set `k` | `k` | ignored |
| 2 | Set A base | row | K coordinate |
| 3 | Set B base | K coordinate | column |
| 4 | Set C base | row | column |
| 5 | Set external byte address | low 32 bits | high 32 bits |
| 6 | Set external row stride | bytes, or zero for packed | ignored |
| 7 | Set weight-ROM base row and groups per K | base row | groups per K |
| 8 | Set K and column offsets within the ROM layer | K offset | column offset |
| 16, 17, 18, 19 | Load A, load B, GEMM, store C | ignored | ignored |
| 20 | GEMM from banked weight ROM | ignored | ignored |

Set dimensions and bases, then load A and B from their external addresses, issue GEMM, and store C to a chosen external address. Setup instructions complete on acceptance; load, GEMM, and store instructions complete when the operation has finished. Run `make test-command` and `make test-riscv-custom` for end-to-end examples.
