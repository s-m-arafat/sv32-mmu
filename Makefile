RTL = rtl/tlb.sv rtl/ptw.sv rtl/mmu.sv
TB  = tb/axi_mem.sv tb/tb_mmu.sv

# make SEED=5 test   runs with other random numbers
SEED ?= 1

.PHONY: test wave lint synth clean

# The testbench ends with $$fatal on a failure, so ./sim returns non-zero
test: obj_dir/sim
	./obj_dir/sim +verilator+seed+$(SEED)

# Writes mmu.vcd (large), open it with: gtkwave mmu.vcd
wave: obj_dir/sim
	./obj_dir/sim +verilator+seed+$(SEED) +vcd

obj_dir/sim: $(RTL) $(TB)
	verilator --binary -j 3 --timing --assert --trace $(RTL) $(TB) --top-module tb_mmu -o sim

lint:
	verilator --lint-only -Wall $(RTL) --top-module mmu

synth:
	yosys -l yosys.log syn/yosys.ys

clean:
	rm -rf obj_dir mmu.vcd yosys.log
