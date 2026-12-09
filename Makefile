VERILATOR ?= verilator
WEIGHT_CHECKPOINT ?= $(HOME)/Downloads/pointpillar_7728.pth
WEIGHT_ROM_DIR ?= build/weight-banks
ROM_BANKS ?= 128
WEIGHT_PYTHON ?= uv run --no-project --with torch --with numpy python

GEMM_RTL = rtl/mac.sv rtl/systolic_array.sv rtl/skew_buffer.sv \
	rtl/array_scheduler.sv rtl/output_row_buffer.sv rtl/gemm_controller.sv \
	rtl/gemm_scratchpad_bank.sv rtl/gemm_scratchpad.sv \
	rtl/banked_weight_rom.sv rtl/gemm_engine.sv
GEMM_TIMER = $(abspath rtl/dv/wall_clock.cpp)

.PHONY: test test-int32 test-array test-array-small test-fp32 test-gemm-small test-gemm-128 test-gemm-1000 test-gemm-tall test-command test-command-128 test-riscv-custom test-riscv-cpp test-weight-rom test-banked-rom test-checkpoint-rom export-weight-rom verify-weight-rom lint-weight-rom
test: test-int32 test-weight-rom test-banked-rom test-array-small test-fp32 test-gemm-small test-command test-riscv-custom test-riscv-cpp

test-int32:
	$(VERILATOR) --binary --timing --Wall --top-module tb_mac --Mdir build/int32 -o tb_mac rtl/mac.sv rtl/dv/tb_mac.sv
	./build/int32/tb_mac

test-weight-rom:
	$(VERILATOR) --binary --timing --Wall --top-module tb_weight_rom --Mdir build/weight-rom -o tb_weight_rom rtl/weight_rom.sv rtl/dv/tb_weight_rom.sv
	./build/weight-rom/tb_weight_rom

test-banked-rom:
	$(VERILATOR) --binary --timing --Wall -j 4 --top-module tb_banked_weight_rom --Mdir build/banked-rom -o tb_banked_weight_rom rtl/laymo_command_pkg.sv $(GEMM_RTL) rtl/laymo_accelerator.sv rtl/laymo_riscv_custom.sv rtl/dv/tb_banked_weight_rom.sv
	./build/banked-rom/tb_banked_weight_rom

export-weight-rom:
	$(WEIGHT_PYTHON) tools/export_banked_weight_rom.py "$(WEIGHT_CHECKPOINT)" "$(WEIGHT_ROM_DIR)" --banks $(ROM_BANKS)

verify-weight-rom: export-weight-rom
	$(WEIGHT_PYTHON) tools/verify_banked_weight_rom.py "$(WEIGHT_CHECKPOINT)" "$(WEIGHT_ROM_DIR)"

test-checkpoint-rom:
	$(WEIGHT_PYTHON) tools/export_banked_weight_rom.py "$(WEIGHT_CHECKPOINT)" build/checkpoint-rom --banks 4 --tensor vfe.pfn_layers.0.linear.weight
	$(WEIGHT_PYTHON) tools/verify_banked_weight_rom.py "$(WEIGHT_CHECKPOINT)" build/checkpoint-rom --expected-layer vfe.pfn_layers.0.linear.weight --expected-output build/checkpoint-rom/expected.mem
	$(VERILATOR) --binary --timing --Wall -j 4 --top-module tb_checkpoint_weight_rom -Ibuild/checkpoint-rom --Mdir build/checkpoint-rom-sim -o tb_checkpoint_weight_rom rtl/laymo_command_pkg.sv $(GEMM_RTL) build/checkpoint-rom/laymo_weight_rom_image.sv rtl/laymo_accelerator.sv rtl/laymo_riscv_custom.sv rtl/laymo_riscv_custom_rom.sv rtl/dv/tb_checkpoint_weight_rom.sv
	./build/checkpoint-rom-sim/tb_checkpoint_weight_rom

lint-weight-rom: export-weight-rom
	$(VERILATOR) --lint-only --Wall --top-module laymo_riscv_custom_rom -I$(WEIGHT_ROM_DIR) rtl/laymo_command_pkg.sv $(GEMM_RTL) $(WEIGHT_ROM_DIR)/laymo_weight_rom_image.sv rtl/laymo_accelerator.sv rtl/laymo_riscv_custom.sv rtl/laymo_riscv_custom_rom.sv

test-array:
	$(VERILATOR) --binary --timing --Wall -j 4 --top-module tb_systolic_array --Mdir build/array128 -o tb_systolic_array rtl/mac.sv rtl/systolic_array.sv rtl/dv/tb_systolic_array.sv
	./build/array128/tb_systolic_array

test-array-small:
	$(VERILATOR) --binary --timing --Wall -GN=3 -GK=4 -GCASES=101 --top-module tb_systolic_array --Mdir build/array-small -o tb_systolic_array rtl/mac.sv rtl/systolic_array.sv rtl/dv/tb_systolic_array.sv
	./build/array-small/tb_systolic_array

test-fp32:
	$(VERILATOR) --binary --timing --Wall --top-module tb_mac_fp32 --Mdir build/fp32 -o tb_mac_fp32 rtl/fp32/fp32_pkg.sv rtl/fp32/mac_fp32.sv rtl/fp32/dv/tb_mac_fp32.sv $(abspath rtl/fp32/dv/fp32_golden.cpp)
	./build/fp32/tb_mac_fp32

test-gemm-small:
	$(VERILATOR) --binary --timing --Wall -j 4 --top-module tb_gemm_engine --Mdir build/gemm-small -o tb_gemm_engine $(GEMM_RTL) rtl/dv/tb_gemm_engine.sv $(GEMM_TIMER)
	./build/gemm-small/tb_gemm_engine

test-gemm-128:
	$(VERILATOR) --binary --timing --Wall -j 4 -GN=128 -GMAX_M=129 -GMAX_P=130 -GMAX_K=129 --top-module tb_gemm_engine --Mdir build/gemm-128 -o tb_gemm_engine $(GEMM_RTL) rtl/dv/tb_gemm_engine.sv $(GEMM_TIMER)
	./build/gemm-128/tb_gemm_engine

test-gemm-1000:
	$(VERILATOR) --binary --timing --Wall -j 4 -GN=128 -GMAX_M=1000 -GMAX_P=1000 -GMAX_K=1000 -GRUN_LARGE=1 --top-module tb_gemm_engine --Mdir build/gemm-1000 -o tb_gemm_engine $(GEMM_RTL) rtl/dv/tb_gemm_engine.sv $(GEMM_TIMER)
	./build/gemm-1000/tb_gemm_engine

test-gemm-tall:
	$(VERILATOR) --binary --timing --Wall -j 4 -GN=128 -GMAX_M=53568 -GMAX_P=64 -GMAX_K=576 -GRUN_TALL=1 --top-module tb_gemm_engine --Mdir build/gemm-tall -o tb_gemm_engine $(GEMM_RTL) rtl/dv/tb_gemm_engine.sv $(GEMM_TIMER)
	./build/gemm-tall/tb_gemm_engine

test-command:
	$(VERILATOR) --binary --timing --Wall -j 4 --top-module tb_laymo_accelerator --Mdir build/command -o tb_laymo_accelerator rtl/laymo_command_pkg.sv $(GEMM_RTL) rtl/laymo_accelerator.sv rtl/dv/tb_laymo_accelerator.sv
	./build/command/tb_laymo_accelerator

test-command-128:
	$(VERILATOR) --binary --timing --Wall -j 8 -GN=128 --top-module tb_laymo_accelerator --Mdir build/command-128 -o tb_laymo_accelerator rtl/laymo_command_pkg.sv $(GEMM_RTL) rtl/laymo_accelerator.sv rtl/dv/tb_laymo_accelerator.sv
	./build/command-128/tb_laymo_accelerator

test-riscv-custom:
	$(VERILATOR) --binary --timing --Wall -j 4 --top-module tb_laymo_riscv_custom --Mdir build/riscv-custom -o tb_laymo_riscv_custom rtl/laymo_command_pkg.sv $(GEMM_RTL) rtl/laymo_accelerator.sv rtl/laymo_riscv_custom.sv rtl/dv/tb_laymo_riscv_custom.sv
	./build/riscv-custom/tb_laymo_riscv_custom

test-riscv-cpp:
	$(VERILATOR) --cc --exe --build --Wall -j 4 -GN=4 -GMAX_M=10 -GMAX_P=10 -GMAX_K=8 "-GA_VECTOR_READ_ENABLE=1'b1" "-GC_VECTOR_WRITE_ENABLE=1'b1" --top-module laymo_riscv_custom --Mdir build/riscv-cpp -o tb_laymo_riscv_cpp rtl/laymo_command_pkg.sv $(GEMM_RTL) rtl/laymo_accelerator.sv rtl/laymo_riscv_custom.sv rtl/dv/tb_laymo_riscv_custom.cpp
	./build/riscv-cpp/tb_laymo_riscv_cpp
