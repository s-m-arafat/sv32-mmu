# TEMPLATE - NOT RUN
# Timing constraints for mmu. The numbers are starting guesses, not results.
# Time unit is ns here. Check the unit used by your library.

create_clock -name clk -period 10.0 [get_ports clk]
set_clock_uncertainty 0.2 [get_clocks clk]

# Assume the logic outside the block uses 30% of the period on each side
set data_inputs [remove_from_collection [all_inputs] [get_ports {clk rst_n}]]
set_input_delay  3.0 -clock clk $data_inputs
set_output_delay 3.0 -clock clk [all_outputs]

# Only valid if rst_n is released synchronously to clk outside this block
set_false_path -from [get_ports rst_n]

# Add a driving cell and an output load from your own library:
# set_driving_cell -lib_cell <BUFFER_CELL> $data_inputs
# set_load <VALUE> [all_outputs]
