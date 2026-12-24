# TEMPLATE - NOT RUN
# Innovus place and route. Run from the project folder after Genus:
#   innovus -files syn/innovus.tcl
# Replace everything written as <LIKE_THIS>. Commands are the legacy style; the
# newer "stylus" interface uses other names.

# 1. Import. The MMMC file ties together libraries, RC corners and out/mmu_mapped.sdc
set init_verilog   out/mmu_netlist.v
set init_top_cell  mmu
set init_lef_file  {<TECH.lef> <STANDARD_CELLS.lef>}
set init_mmmc_file <PATH_TO_MMMC.tcl>
set init_pwr_net   VDD
set init_gnd_net   VSS
init_design

# 2. Floorplan: aspect ratio 1, 60% utilisation, 10 um margins
floorPlan -r 1.0 0.6 10 10 10 10

# 3. Power. Layer names, widths and spacing come from your technology.
globalNetConnect VDD -type pgpin -pin VDD -inst *
globalNetConnect VSS -type pgpin -pin VSS -inst *
addRing -nets {VDD VSS} -width <W> -spacing <S> \
        -layer {top <M_H> bottom <M_H> left <M_V> right <M_V>}
sroute -nets {VDD VSS}

# 4. Placement, clock tree, routing. Look at timing after every step.
place_opt_design
ccopt_design
optDesign -postCTS -hold    ;# hold is only meaningful once the clock tree is real
routeDesign
setAnalysisMode -analysisType onChipVariation
optDesign -postRoute -setup -hold

# 5. Checks and reports
verify_drc          -report out/innovus_drc.rpt
verifyConnectivity  -report out/innovus_connectivity.rpt
report_timing       > out/innovus_timing.rpt
report_power        > out/innovus_power.rpt
summaryReport -noHtml -outfile out/innovus_summary.rpt

saveDesign out/mmu.enc
