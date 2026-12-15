# Out-of-context (OOC) clock constraint for csail2019_solver_core on AWS F2 (XCVU47P).
# ooc_synth.tcl overrides the clock period dynamically via create_clock; this XDC
# provides a standalone 250 MHz default and marks rst_n false-path.

create_clock -name clk -period 4.000 [get_ports clk]
set_false_path -from [get_ports rst_n]
