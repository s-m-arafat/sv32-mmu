# TEMPLATE - NOT RUN
# Genus synthesis. Run from the project folder: genus -files syn/genus.tcl
# Replace everything written as <LIKE_THIS>. Check each command against the
# manual of your Genus version.

set_db init_lib_search_path <PATH_TO_LIB_FOLDER>
set_db library <SLOW_CORNER.lib>

read_hdl -sv {rtl/tlb.sv rtl/ptw.sv rtl/mmu.sv}
elaborate mmu
check_design -unresolved
read_sdc syn/mmu.sdc

syn_generic     ;# RTL to generic gates
syn_map         ;# generic gates to library cells
syn_opt         ;# improve timing and area

file mkdir out
report_timing > out/genus_timing.rpt
report_area   > out/genus_area.rpt
report_power  > out/genus_power.rpt

write_hdl > out/mmu_netlist.v
write_sdc > out/mmu_mapped.sdc
