# Laymo synthesis and timing log

## Baseline and setup

- **Project source:** `git@github.com:EECS570Laymo/laymo_hardware.git`, cloned to
  `~/laymo_hardware` on CAEN. The local checkout already had uncommitted RTL
  work, so that working tree was synced over the clone before synthesis. No
  changes were committed or pushed.
- **Synthesis tool:** Synopsys Design Compiler V-2023.12-SP5 on CAEN.
- **Library:** EECS 470 `lec25dscc25_TT` standard-cell library, with the
  `tsmcwire` top-level wire-load model from the course Tcl.
- **Clock target:** 10 ns (100 MHz) for the initial baseline. The project had
  no stated clock target, so this is a starting constraint, not a final
  frequency claim.
- **Optimization:** `compile_ultra`, with no retiming. Retiming can move
  registers and change cycle-level behavior. The 2023.12-SP5 manual says
  `-timing_high_effort_script` is ignored, so the flow uses `compile_ultra`
  itself instead of relying on that obsolete switch.
- **Reports:** area, constraints, and the 20 worst timing paths are kept under
  `synth/results/<run-tag>/` on CAEN; generated outputs are ignored by Git.

## Initial 10 ns timing findings

The first MAC and controller runs completed using `compile_ultra`. These are
pre-layout wire-load estimates; they do not include placed-and-routed
interconnect parasitics.

| Block | Worst path | Arrival / required | Slack | Interpretation |
| --- | --- | ---: | ---: | --- |
| `mac` | `acc_reg[11]` → `acc_reg[63]` | 7.87 / 9.43 ns | +1.56 ns | Carry propagation through the 64-bit accumulator feedback adder. The multiplier is not on this worst path. |
| `gemm_controller` (original 32-bit counter) | `request_k_reg[1]` → `request_k_reg[5]` (similar paths reach higher bits) | 7.87 / 9.43 ns | +1.56 ns | Increment/enable logic for the 32-bit `request_k` counter. |

The 10 ns target meets these small-block timing checks with margin. The
pre-layout minimum implied by the MAC path is about 8.4 ns, but placement and
routing can add delay. **10 ns is the realistic initial target; 9 ns is the
next aggressive target to evaluate after the bounded-counter change and full
hierarchy reports.**

## Changes made

1. **Copied the EECS 470 `470synth.tcl` into `synth/`.** This gives Laymo a
   repeatable Design Compiler flow using the course's library and constraints.
   The clock/reset names are configurable, with Laymo's `clk` and `rst_n` used
   by the run script.
2. **Switched the synthesis command from `compile -map_effort medium` to
   `compile_ultra`.** The first command favored shorter synthesis runs; the
   latter is Design Compiler's high-effort optimizer for timing and quality of
   results. Retiming remains disabled so register boundaries and cycle
   behavior are unchanged.
3. **Added `synth/run_470_synthesis.sh` and `synth/README.md`.** The script
   loads the CAEN Design Compiler module, applies a 10 ns clock by default,
   and synthesizes blocks in increasing size. `CLOCK_PERIOD` and `SYNTH_RUN`
   can be overridden. Reports and netlists are grouped by run tag so the
   original baseline is retained.
4. **Made `skew_buffer`'s internal array range legal for zero delay.** The
   first scheduler synthesis failed because Design Compiler evaluated the
   array range for `DELAY=0`, despite the bypass generate branch. A safe
   minimum declaration depth is now used; the zero-delay lane still directly
   bypasses data and validity, so its behavior is unchanged.
5. **Narrowed the engine's request counter to its configured K capacity.** The
   first controller path showed that a 32-bit `request_k` incrementer was
   unnecessarily wide when the engine is configured for `MAX_K=256`. The
   controller now derives the counter width as `clog2(MAX_K+1)`; the engine
   passes its `MAX_K` setting. That is 9 bits for the current 256-element K
   capacity. A standalone controller defaults to the full 32-bit unsigned
   range, so its existing unconstrained interface behavior is retained.
6. **Kept the MAC accumulator at 64 bits.** Reducing it to 32 or 16 bits would
   truncate the documented Q16.16 result and change overflow behavior. The
   MAC carry path will be targeted with a faster 64-bit adder structure rather
   than dropping accumulator bits or inserting a pipeline stage.
7. **Replaced the MAC's single 64-bit `+` with eight 8-bit carry-select
   groups.** Each group computes its sum for carry-in 0 and carry-in 1; the
   actual carry selects the corresponding result. This preserves the exact
   64-bit modulo sum and same-cycle accumulator update, while shortening the
   carry propagation between groups. Design Compiler measured the MAC worst
   arrival time at 4.59 ns versus 7.87 ns in the baseline, with +4.84 ns slack
   versus +1.56 ns at a 10 ns target. Mapped cell area grew from about 248.8k
   to 254.2k (about 2.2%).

## Synthesis progress

- **Completed, initial source:** `mac`; worst slack +1.56 ns at 10 ns.
- **Completed, initial source:** `gemm_controller` with 32-bit request counter;
  worst slack +1.56 ns at 10 ns.
- **Blocked, initial source:** `array_scheduler` did not elaborate because of
  the zero-delay `skew_buffer` array range. The range fix above is in the
  source; the staged rerun is in progress.
- **Completed, bounded controller:** `MAX_K=256` reduces the request counter
  from 32 bits to 9. Its worst slack improved from +1.56 ns to +2.29 ns at
  10 ns (about 0.73 ns better). The new worst path starts and ends in
  `snapshot_row_reg`, revealing another 32-bit row counter that only needs to
  address rows within a 128-row tile. The source now sizes it to `clog2(N)`
  bits and its row-count comparison to `clog2(N+1)` bits. The clean rerun
  measured 6.16 ns arrival and +3.27 ns slack at 10 ns; the new critical path
  is `tile_p0_reg` to `tile_m0_reg`, rather than a counter path. Cell area fell
  from about 123.0k to 98.2k (about 20%).
- **Completed, updated source:** the carry-select MAC and narrowed controller
  both synthesized cleanly in the Stage 3 focused run.
- **Completed, output-row buffer:** `output_row_buffer` at `N=128` has a 6.57 ns
  worst arrival time and +2.86 ns slack at 10 ns. The critical path is from
  `out_valid_reg` to `out_data_reg`; mapped area is about 2.44 million library
  units.
- **In progress:** 128-lane scheduler synthesis after the zero-delay
  `skew_buffer` range fix, followed by the output-row buffer. The scheduler
  has elaborated and is in `compile_ultra` mapping; its large register count
  makes this substantially slower than the small blocks. The first optimizer
  summary was about 147 million library area units; the latest WLM backend
  estimate is about 108.8 million. Its summary currently shows zero worst
  negative slack at 10 ns; final area and detailed critical-path timing are
  pending.

## Next timing work

- Inspect the scheduler timing report when mapping completes, then assess the
  output buffer and progressively larger blocks against the available CAEN
  memory and the focused block results.
- Inspect the full 128×128 array and default-capacity GEMM engine paths and
  area. These reports determine whether the MAC adder, scheduler, or scratchpad
  decode is actually limiting the integrated design.
- Try a 9 ns target after the 10 ns full-design run; keep 10 ns if the
  estimated path margin or physical effects make 9 ns unreliable.

## Overnight full design run

The detached tmux session `laymo-overnight` on `caen-vnc-mi05` waits for the
existing scheduler and output buffer batch to exit. It then synthesizes the full
`laymo_riscv_custom` hierarchy at N=128 with capacities of 256 and a 10 ns
clock. A passing reported setup timing check triggers a second run at 9 ns.
The launcher snapshots RTL and Tcl, stores both iterations in the same dated
results folder, and limits process virtual memory to 80% of available RAM at
launch of the full compile. A flat compile may exceed that limit. See
`progress.log` and the per-period DC log for completion or failure.

## Correction after checking all timing groups

The MAC slack improvement from +1.56 to +4.84 ns applies to the accumulator
feedback path in the clk group. In both MAC builds the worst input-group
slack is 0.00 ns at report precision with the 10 ns constraint. The limiting
input starts at b[1] in the carry-select version. The MAC has no demonstrated
overall timing margin from this change. Compare both implementations at a
tighter constraint and measure the operand-register through multiplier path
inside the array before accepting the 2.2% area increase per MAC.
The scratchpad holds 8,388,608 bits at default capacity. Check memory mapping
and bank-selection timing, including the combinational host C read, before
changing precision or memory latency.

## TSMC 65 nm MAC trial

The same MAC RTL mapped at 10 ns into the ARM CLN65GP RVT typical library
(1.0 V, 25 °C). DC reports 2,637 combinational cells, 64 flip-flops, zero
black boxes, and total cell area 9,300.40 library units. Worst setup slack
is +3.88 ns from a[2] to acc_reg[63]. Feedback slack is +8.31 ns. The
library selected no wire-load model, so these are cell-level estimates.
The separate run tag is tsmc65_mac_10ns.

## Clock versus cycles at 65 nm

At 3 ns the direct 2×2 array's tightest reported register path is the A
forwarding register into the neighboring PE accumulator (+0.00 ns). The
controller has +1.25 ns register slack. The standalone direct MAC has +0.05
ns worst slack versus +0.01 ns for the optional pipelined MAC. On the 4×4
simulation with M=P=128, K=9, no injected stalls, the direct GEMM uses
19,463 cycles and the pipeline uses 22,535. Both require another 2,306 cycles
for scalar preload. With preload included, matching a 3 ns direct engine
requires a pipelined period below 2.63 ns. With GEMM alone the threshold
is 2.59 ns. These are workload-specific estimates from RTL cycles.

The detached CAEN session laymo65-fast runs the direct and pipelined MACs,
controller, four-bank scratchpad, both 2×2 array variants, and output buffer
at 2.5 ns and 2 ns. Each period has its own sweep65_<period> result directory.
Timing uses typical cells and no routed interconnect. The four-bank scratchpad
uses 16 words per bank; the separate two-bank depth experiment uses 512.

## Fixed-bank GEMM and 65 nm overnight run

Each GEMM lane now reads its matching A/B bank and writes its matching C bank.
The accelerator rejects misaligned local A-row, B-column and C-column origins
on GEMM. Scalar DMA keeps individual-bank addressing. Partial tiles keep their
lane masks. Address registers for DMA now advance the row base by the stride at
a completed row, removing row-index multiplication without adding transfer cycles.
The standard make test suite passed, including 50,360 GEMM output checks,
RISC-V instruction tests, strided transfers and three separate alignment errors.

On caen-vnc-mi05, the fixed65 session runs four-bank scratchpad synthesis at
3, 2.5, and 2 ns. The laymo65-integrated session maps a 2×2 top with small
memories at 2.5 ns. The laymo65-full session queues the snapshot of the full
128×128 custom-instruction top at 2.5 ns with hierarchy preserved. Its queue
log is synth/results/fixed65/full_2p5ns/progress.log. The runner waits for
9 GiB of available memory and caps its address space at 85% of memory then
available. The scratchpad is currently mapped as standard cells.

At 19:40 ET the user requested immediate launch. The laymo65-full session
started the full 2.5 ns compile. If the first attempt fails, its launcher
waits for more memory and retries once in fixed65/full_2p5ns_retry.

### Fixed-bank measurements and next implementation iteration (Nov 20)

- The fixed-bank `gemm_scratchpad` at N=4, MAX_M/P/K=8 completed at 3 ns in
  `synth/results/fixed65/3/scratchpad_small/`. Cell area is 128,345.2 library
  units and worst setup slack is +0.00 ns. The reported worst path is
  `write_c_col_base[1]` to `c_bank_reg[3][7][16]`.
- For the same configuration, the rotating-bank 3 ns result was 134,516.4
  units, also at +0.00 ns. The direct-bank change reduces mapped area by about
  4.6% in this small case. It does not add timing margin at a 3 ns target.
- The 2x2 integrated custom-instruction top completed at 2.5 ns in
  `synth/results/fixed65/integrated_2p5ns/custom_small/`: 75,852.4 area units,
  +0.00 ns worst slack. The path is `accelerator/col_idx_reg[0]` to the B-bank
  storage register. This points to excess width in the accelerator's DMA
  counters/address path, not a MAC path.
- Based on that report, the accelerator's internal row and column transfer
  counters are now sized to the configured M/K and P/K capacities. External
  command fields remain 32 bits, and the existing range checks reject larger
  transfers before the counters are used. Explicit zero extension keeps the
  existing 32-bit scratchpad address interface intact. `make test` passed
  after this change, including the DMA and custom-instruction tests. A new
  N=2 integrated 2.5 ns synthesis is queued in tmux `counter-opt`; its source
  snapshot is `synth/results/fixed65/counter-opt-source/`.
- The flat N=128 custom-instruction top at 2.5 ns has failed twice on the
  current CAEN host: the initial run at about 7.8 GiB allocated and a
  higher-memory retry at about 8.6 GiB. Logs are retained under
  `synth/results/fixed65/full_2p5ns/`, `full_2p5ns_retry/`, and
  `full_2p5ns_retry2/`. The design contains over eight million scratchpad bits
  when mapped as standard cells. The retry2 attempt had an 11.2 GiB process
  limit, but Design Compiler still ran out of memory at about 9.0 GiB.
- To free memory for current runs, two obsolete experiments based on the
  earlier source were stopped: the 250 nm 128-lane scheduler run after more
  than four hours in delay optimization, and a deep rotating-bank scratchpad
  run. Their partial logs remain in their original result folders. The
  current fixed-bank scratchpad sweep and its integrated-top measurements
  were run separately under tmux.

### 2 ns to 2.5 ns focused block results

- Fixed-bank N=4 scratchpad, MAX_M/P/K=8:
  - At 2.5 ns: 129,046.4 area units; +0.00 ns minimum reported slack. The
    tight path is `write_p0[1]` to a C-bank register.
  - At 2 ns: 129,538.4 area units; +0.00 ns minimum reported slack. The path
    is `write_c_col_base[6]` to a C-bank register.
- N=2 integrated custom top at 2.5 ns, after narrowing the accelerator's
  transfer counters: 73,099.6 area units, down from 75,852.4 (about 3.6%).
  The old critical path from `col_idx` into the B-bank write is gone; the
  reported path moves into an A pipeline register and the PE accumulator.
- The standalone controller at 2 ns maps to 4,455.2 area units. Its tight
  path is the `tile_m0` increment path. The 128-row output buffer at 2 ns maps
  to 106,782.0 units; `out_ready` to an output data register is its tight
  path. Both are at +0.00 ns in the report, so 2 ns is a boundary result,
  without useful timing margin.
- A second scratchpad revision narrows the configured row, column, and K
  address arithmetic before the address calculation. Its N=4 standalone
  2.5 ns run reports 126,910.8 area units (about 1.7% below the original
  129,046.4) and +0.31 ns slack. The critical path shifts from the C write
  address to the scalar B-load path, `host_b_col[17]` to a B-bank register.
  The integrated version and another refinement of the scalar load address
  are now running from separate immutable source snapshots.
- The following controller iteration narrows the stored M/P dimensions and
  tile origins to their configured capacities, with the accelerator's bounds
  check as the contract. Its `make test` run passed. A 2 ns controller
  synthesis and 2.5 ns integrated synthesis are queued in tmux
  `ctrl-width-opt`; a source snapshot with the narrower scalar B address is
  queued in `host-index-opt`.

#### Controller width result

The narrowed controller completed at 2 ns: area is 1,918.4 units versus
4,455.2 before the change (about 57% lower), and minimum setup slack improved
from +0.00 ns to +0.80 ns. The limiting path moved from the 32-bit tile M
origin update to the bounded `request_k` incrementer (`request_k_reg[1]` to
`request_k_reg[2]`). This change preserves the controller's tile and handshake
cycles for supported dimensions; no pipeline was added.

The 2x2 integrated custom top with the narrower controller completed at
2.5 ns with 70,400.0 area units, down from 75,852.4 in the original fixed-bank
small-top report (about 7.2%). The path now runs from a B pipeline register to
the PE accumulator. The critical point is inside the compute array, and the
report still shows +0.00 ns at 2.5 ns.

The scratchpad address-width revision's standalone 2.5 ns result reduced area
to 126,910.8 units from 129,046.4 (about 1.7%) and moved the path to the
32-bit scalar B-load column input. A follow-up narrows the scalar A/B row,
column, and K indices too; its standalone and integrated reports are pending.

The scalar A/B address follow-up completed at 2.5 ns with 126,514.0 area units
and +0.90 ns slack, versus 126,910.8 and +0.31 ns for the first narrow-address
revision. The critical path moved to the vector A preload address input,
`host_a_vec_k[8]` to an A-bank register. The software accelerator currently
ties vector preload off, so this path belongs to the engine's direct vector
preload interface; the integrated small-top comparison is running separately.

With the controller and scalar address changes combined, the N=2 integrated
top measured 67,362.4 area units at 2.5 ns, down about 11.2% from the original
75,852.4. Its tight path remains inside the compute array, from an A pipeline
register to the PE accumulator, at +0.00 ns. The data-address-path iteration
is now running as `ptr-opt`.

The new integrated critical path from `col_idx` to the top-level 64-bit DMA
address led to a registered current-address pointer. It loads the command's
base address and advances by one word on the existing transfer completion or
acceptance edge; at each row end it takes the already computed next row base.
This removes the 64-bit combinational adder from the request output without
adding a transfer cycle. `make test` passed with this change, and its 2.5 ns
integrated synthesis was run separately from the host-index comparison.

That synthesis completed with 68,956.0 area units. The overall worst path is
still in the PE multiply/accumulate path at +0.00 ns, but the former
`col_idx`-to-`mem_req_addr[63]` output path (2.26 ns arrival in the previous
revision) is removed. The current address output comes from the pointer
register; the row-stride update is now a register-to-register path. The small
top area is about 2.4% higher than the preceding 67,362.4-unit revision, with
no extra cycles. Keep the pointer because it removes the long DMA output path;
its relative area cost is tiny in the 128-lane top.

The standalone full-capacity scratchpad exceeded the process memory limit at
about 9.4 GiB. To preserve the memory hierarchy, the scratchpad was split into
a reusable single-bank module with the same synchronous read and write
behavior. The bank-level compile succeeded at a 2.5 ns target with 977,741.2
area units and +1.92 ns slack; its worst path is an A-bank register to the
registered read-data output. It contains no SRAM macros, so the arrays map to
standard cells. The N=128 wrapper read the bank DDC and elaborated, but Design
Compiler ran out of memory during mapping at 9,713 MB allocated. The full custom
top stage consequently never started. Previous flat full-top and full-capacity
scratchpad attempts also exceeded the CAEN memory limit. The structural refactor
does not add cycles, and the full test suite passed after it.

A 2 ns resynthesis of the bounded N=128 controller reconfirmed its earlier
result: 1,918.4 area units and +0.80 ns worst slack, with the `request_k`
increment as the limiting internal path. A separate N=128 array-scheduler
compile was stopped while it was uniquifying the lane delay chains because its
memory use grew alongside the bank-level mapping. It produced no final report;
partial logs remain under `synth/results/fixed65/small_followup/array_scheduler`.

On Nov. 21, a fresh single-core full `laymo_riscv_custom` top run was attempted
at 2.5 ns with a 10.7 GiB virtual-memory cap, leaving headroom on the CAEN
host. It compiled the scratchpad and scheduler, then Design Compiler ran out of
memory while building the N=128 systolic array: 8,491,772 KB allocated with a
4,227,072-byte request. The run produced no mapped top-level netlist, area, or
timing report. The host's available memory recovered after the process exited.
There are no `slack (VIOLATED)` entries in the completed fixed65 reports. The
closest completed paths are the N=128 output-row buffer at 2 ns (+0.02 ns) and
the N=2 integrated PE MAC path at 2.5 ns (rounds to +0.00 ns); both meet their
constraints nominally but have little margin. The full N=128 top has no timing
result because mapping never completed.
