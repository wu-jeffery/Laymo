#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TCL="$ROOT/synth/470synth.tcl"
PERIOD="${CLOCK_PERIOD:-10.0}"
RUN_TAG="${SYNTH_RUN:-current}"

export MODULEPATH="${MODULEPATH:-}"
export FPATH="${FPATH:-}"
source /etc/profile.d/00-modulepath.sh
source /etc/profile.d/modules.sh
module use /usr/caen/misc/modules
module load synopsys-synth/2023.12-SP5

run_case() {
    local case_name="$1" top="$2" params="$3"
    shift 3
    local out="$ROOT/synth/results/$RUN_TAG/$case_name"
    local srcs=()
    mkdir -p "$out"
    for src in "$@"; do srcs+=("$ROOT/$src"); done
    echo "=== $case_name: $top (clock ${PERIOD} ns) ==="
    (
        cd "$out"
        CLOCK_PERIOD="$PERIOD" CLOCK_NAME=clk RESET_NAME=rst_n \
        DC_SHELL_MULTICORE="${DC_SHELL_MULTICORE:-4}" \
        MODULE="$top" PARAMS="$params" SOURCES="${srcs[*]}" \
        dc_shell-t -f "$TCL"
    ) 2>&1 | tee "$out/$case_name.log"
}

GEMM_RTL=(
    rtl/mac.sv
    rtl/systolic_array.sv
    rtl/skew_buffer.sv
    rtl/array_scheduler.sv
    rtl/output_row_buffer.sv
    rtl/gemm_controller.sv
    rtl/gemm_scratchpad_bank.sv
    rtl/gemm_scratchpad.sv
    rtl/gemm_engine.sv
)
ALL=()
if (($#)); then ALL=("$@"); else ALL=(mac control scheduler output array scratchpad engine accelerator custom); fi

for target in "${ALL[@]}"; do
    case "$target" in
        mac)
            run_case mac mac "" rtl/mac.sv ;;
        mac-piped)
            run_case mac_pipelined mac "PIPELINED=1" rtl/mac.sv ;;
        control)
            run_case gemm_controller gemm_controller "N=128,MAX_K=256" rtl/gemm_controller.sv ;;
        scheduler)
            run_case array_scheduler array_scheduler "N=128" rtl/skew_buffer.sv rtl/array_scheduler.sv ;;
        output)
            run_case output_row_buffer output_row_buffer "N=128" rtl/output_row_buffer.sv ;;
        array-small|array-small-piped)
            piped=0
            if [[ $target == array-small-piped ]]; then piped=1; fi
            run_case "$target" systolic_array "N=2,ENABLE_SNAPSHOT=1,PIPELINED_MAC=$piped" rtl/mac.sv rtl/systolic_array.sv ;;
        array)
            run_case systolic_array systolic_array "N=128" rtl/mac.sv rtl/systolic_array.sv ;;
        array-full)
            run_case systolic_array_full systolic_array "N=128,ENABLE_SNAPSHOT=1,PIPELINED_MAC=0" rtl/mac.sv rtl/systolic_array.sv ;;
        scratchpad-deep)
            run_case scratchpad_deep gemm_scratchpad "N=2,MAX_M=32,MAX_P=32,MAX_K=32" rtl/gemm_scratchpad_bank.sv rtl/gemm_scratchpad.sv ;;
        scratchpad-small)
            run_case scratchpad_small gemm_scratchpad "N=4,MAX_M=8,MAX_P=8,MAX_K=8" rtl/gemm_scratchpad_bank.sv rtl/gemm_scratchpad.sv ;;
        scratchpad)
            run_case gemm_scratchpad gemm_scratchpad "N=128,MAX_M=256,MAX_P=256,MAX_K=256" rtl/gemm_scratchpad_bank.sv rtl/gemm_scratchpad.sv ;;
        scratchpad-bank)
            run_case gemm_scratchpad_bank gemm_scratchpad_bank "A_DEPTH=512,B_DEPTH=512,C_DEPTH=512,A_BITS=9,B_BITS=9,C_BITS=9" rtl/gemm_scratchpad_bank.sv ;;
        engine)
            run_case gemm_engine gemm_engine "N=128,MAX_M=256,MAX_P=256,MAX_K=256" "${GEMM_RTL[@]}" ;;
        accelerator)
            run_case laymo_accelerator laymo_accelerator "N=128,MAX_M=256,MAX_P=256,MAX_K=256" rtl/laymo_command_pkg.sv "${GEMM_RTL[@]}" rtl/laymo_accelerator.sv ;;
        custom-small)
            run_case custom_small laymo_riscv_custom "N=2,MAX_M=2,MAX_P=2,MAX_K=2" rtl/laymo_command_pkg.sv "${GEMM_RTL[@]}" rtl/laymo_accelerator.sv rtl/laymo_riscv_custom.sv ;;
        custom)
            run_case laymo_riscv_custom laymo_riscv_custom "N=128,MAX_M=256,MAX_P=256,MAX_K=256" rtl/laymo_command_pkg.sv "${GEMM_RTL[@]}" rtl/laymo_accelerator.sv rtl/laymo_riscv_custom.sv ;;
        *) echo "Unknown synthesis target: $target" >&2; exit 2 ;;
    esac
done
