# EECS 470 Design Compiler flow

`470synth.tcl` is the EECS 470 Design Compiler script, adapted for Laymo's
`clk` and active-low `rst_n` ports. It uses `compile_ultra`, Design Compiler's
high-effort timing optimizer. Register retiming is disabled so the RTL's
cycle-level behavior is preserved. The report includes the 20 worst timing
paths, cell area, and constraint checks.

Run on CAEN from this project directory:

```sh
CLOCK_PERIOD=10.0 synth/run_470_synthesis.sh
```

The default 10 ns target is a baseline assumption because the project does not
yet specify a clock target. Override `CLOCK_PERIOD` to explore a different
target. The script synthesizes small blocks first, then the 128x128 array,
default-capacity scratchpad, GEMM engine, accelerator, and custom-instruction
wrapper. You can select stages by name, for example:

```sh
synth/run_470_synthesis.sh mac control scheduler
```

Reports, netlists, and Design Compiler databases are written under
`synth/results/<run-tag>/` and are ignored by Git. Set `SYNTH_RUN` to keep
separate baseline and optimized runs side by side.

To map the MAC to the ARM TSMC 65 nm typical library on CAEN, run:

    SYNTH_NODE=tsmc65 SYNTH_RUN=tsmc65_mac_10ns CLOCK_PERIOD=10 synth/run_470_synthesis.sh mac

Use a distinct run tag per node and period. The 65 nm profile uses the library's
wire-load selection, a BUFX1MA10TR input driver and a 0.010 output load in
library capacitance units. Reports and mapped netlists are under
`synth/results/<run tag>/mac/`.
