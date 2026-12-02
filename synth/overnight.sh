#!/usr/bin/env bash
# Run from the remote checkout. Launch inside tmux on the synthesis host.
set -euo pipefail
cd "$(dirname "$0")/.."
run_id="overnight-$(date +%Y%m%d-%H%M%S)-$$"
run_dir="$PWD/synth/results/$run_id"
mkdir -p "$run_dir/source/synth"
exec > >(tee "$run_dir/progress.log") 2>&1
cp -R rtl "$run_dir/source/"
cp synth/{470synth.tcl,run_470_synthesis.sh} "$run_dir/source/synth/"
ln -s "$run_dir" "$run_dir/source/synth/results"
echo "Started $run_id on $(hostname) at $(date)"
if [[ -n ${1:-} ]]; then
    echo "Waiting for staged synthesis process $1 to finish"
    while kill -0 "$1" 2>/dev/null; do sleep 60; done
fi
# Leave RAM for the OS and other processes on this shared workstation.
available_kb=$(awk '/MemAvailable:/ {print $2}' /proc/meminfo)
ulimit -v "$((available_kb * 80 / 100))"
for period in 10 9; do
    echo "Starting full laymo_riscv_custom at $period ns on $(date)"
    CLOCK_PERIOD=$period SYNTH_RUN="clock-$period" "$run_dir/source/synth/run_470_synthesis.sh" custom || {
        echo "Synthesis failed at $period ns. See clock-$period/laymo_riscv_custom."
        exit 1
    }
    reports=("$run_dir/clock-$period/laymo_riscv_custom/"*.rep)
    if ! grep -Eq '^[[:space:]]*slack \(MET\)' "${reports[0]}" || grep -Eq '^[[:space:]]*slack \(VIOLATED\)' "${reports[0]}"; then
        echo "Review timing before tightening the clock."
        exit 1
    fi
done
echo "Completed both periods on $(date)"
