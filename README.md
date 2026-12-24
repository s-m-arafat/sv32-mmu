# Sv32 MMU (SystemVerilog)

Study project. The first version was written with Claude (AI); I am working through it line by line and rewriting it.

Translates RISC-V Sv32 virtual addresses (32 bits) to physical addresses (34 bits).
It has a 16-entry fully associative TLB, a two-level page-table walker that reads
PTEs over an AXI4-Lite style read channel, and the permission checks.

## Files (suggested reading order)
- `rtl/mmu.sv` top: request FSM, permission check, physical address
- `rtl/tlb.sv` TLB with ASID, global pages, 4 MB pages, round-robin replacement
- `rtl/ptw.sv` page-table walker and AXI read master
- `tb/axi_mem.sv` memory model with random delays and bus errors
- `tb/tb_mmu.sv` self-checking testbench with a reference translate function
- `syn/yosys.ys` generic synthesis; `syn/genus.tcl`, `syn/innovus.tcl`, `syn/mmu.sdc` templates, not run

## How to run
Needs Verilator 5, Yosys, make and g++.

    make test          # build and simulate, make fails if a check fails
    make SEED=5 test   # other random numbers
    make wave          # also writes mmu.vcd for GTKWave
    make lint
    make synth

## What was tested
- `make test`, Verilator 5.055, seeds 1 to 10: each run printed `PASS: 52593 checks`.
  12288 checks try every value of the 8 PTE flag bits at both levels with U/S mode, SUM,
  MXR and all access types. 40000 are random. The rest are directed tests.
- 12 bugs were put into a copy of the RTL one at a time, seed 1. The first testbench
  missed 7 of them (for example: using live inputs instead of the saved request, a 2-cycle
  `resp_valid`, an unconnected VPN or ASID bit). After adding checks, all 12 fail `make test`.
- `make lint` (`verilator -Wall`): no warnings, with one unused-bits waiver in `mmu.sv`.
- `make synth`, Yosys 0.72+113: **3295 generic cells** (1196 are flip-flops): tlb 2871,
  mmu 245, ptw 179. This is Yosys generic only, not a timing or silicon area result.

## Design choices and limits
- One request at a time. `resp_valid` is a pulse, the requester must take it.
- A=0, or a store with D=0, gives a page fault. Hardware never writes A or D.
- A pointer PTE with D, A or U set gives a page fault (these bits are reserved).
- SFENCE.VMA always flushes the whole TLB; address and ASID operands are ignored.
  Software must also use it after changing satp.PPN without changing the ASID.
- Faults are not cached. `priv` must be the effective privilege (MPRV not handled).
- AXI: read channel only, no `arprot`. No PMP/PMA checks, no hypervisor support.
- No functional coverage, formal proof, gate-level simulation or FPGA test was done.

## Not done: Genus / Innovus
Genus/Innovus synthesis, floorplan, CTS, routing and frequency/area/power analysis have
NOT been done. Steps: 1. fill in the library, LEF and MMMC paths, 2. Genus synthesis,
3. floorplan and power, 4. placement, 5. CTS, 6. routing, 7. DRC, timing and power reports.

| Result (from my own run) | After Genus | After Innovus |
|---|---|---|
| Library / corner | | |
| Clock period, WNS | | |
| Cell area | | |
| Power | | |
| DRC violations | | |
