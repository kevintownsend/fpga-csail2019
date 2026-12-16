# Non-project Vivado batch script for out-of-context (OOC) synthesis & implementation
# of fpga-csail2019 RTL on AWS EC2 F2 (xcvu47p-fsvh2892-2-e).

array set opts {
  part        xcvu47p-fsvh2892-2-e
  top         csail2019_solver_core
  mod_bits    256
  limb_w      16
  fold_factor 4
  chunk_w     9
  read_phases 1
  rom_mode    0
  clk_period  4.0
  threads     4
  do_impl     0
  use_f2_xdc  0
  out_dir     .
  repo_root   .
}

if {([llength $argv] % 2) != 0} {
  puts stderr "ERROR: -tclargs must be key value pairs, got: $argv"
  exit 1
}

foreach {k v} $argv {
  if {![info exists opts($k)]} {
    puts stderr "ERROR: Unknown tclarg '$k'"
    exit 1
  }
  set opts($k) $v
}

set_param general.maxThreads $opts(threads)

set rpt_dir [file join $opts(out_dir) reports]
file mkdir $rpt_dir

set rtl_files [list \
  [file join $opts(repo_root) rtl include csail2019_pkg.sv] \
  [file join $opts(repo_root) rtl primitives limb_mul_dsp48.sv] \
  [file join $opts(repo_root) rtl primitives col_compressor.sv] \
  [file join $opts(repo_root) rtl primitives tdp_ram_slice.sv] \
  [file join $opts(repo_root) rtl primitives reduction_table_bank.sv] \
  [file join $opts(repo_root) rtl core squarer_slice.sv] \
  [file join $opts(repo_root) rtl core horner_reducer.sv] \
  [file join $opts(repo_root) rtl core csail2019_solver_core.sv] \
  [file join $opts(repo_root) aws cl_csail2019 design csail2019_ocl_regs.sv] \
  [file join $opts(repo_root) aws cl_csail2019 design csail2019_ocl_top.sv] \
]

foreach f $rtl_files {
  read_verilog -sv $f
}

set base_limbs   [expr {$opts(mod_bits) / $opts(limb_w)}]
set limb_bits    17
set window_limbs [expr {$base_limbs / $opts(fold_factor)}]
set reduce_limbs [expr {$window_limbs + 3}]

set synth_cmd [list synth_design -mode out_of_context -top $opts(top) -part $opts(part)]
if {$opts(top) eq "csail2019_solver_core" || $opts(top) eq "csail2019_ocl_top"} {
  lappend synth_cmd -generic "MOD_BITS=$opts(mod_bits)"
  lappend synth_cmd -generic "LIMB_W=$opts(limb_w)"
  lappend synth_cmd -generic "FOLD_FACTOR=$opts(fold_factor)"
  lappend synth_cmd -generic "TABLE_CHUNK_W=$opts(chunk_w)"
  lappend synth_cmd -generic "READ_PHASES=$opts(read_phases)"
  lappend synth_cmd -generic "TABLE_ROM_MODE=$opts(rom_mode)"
} elseif {$opts(top) eq "horner_reducer"} {
  lappend synth_cmd -generic "MOD_BITS=$opts(mod_bits)"
  lappend synth_cmd -generic "LIMB_W=$opts(limb_w)"
  lappend synth_cmd -generic "FOLD_FACTOR=$opts(fold_factor)"
  lappend synth_cmd -generic "TABLE_CHUNK_W=$opts(chunk_w)"
  lappend synth_cmd -generic "READ_PHASES=$opts(read_phases)"
  lappend synth_cmd -generic "TABLE_ROM_MODE=$opts(rom_mode)"
} elseif {$opts(top) eq "reduction_table_bank"} {
  lappend synth_cmd -generic "MOD_BITS=$opts(mod_bits)"
  lappend synth_cmd -generic "LIMB_BITS=$limb_bits"
  lappend synth_cmd -generic "REDUCE_LIMBS=$reduce_limbs"
  lappend synth_cmd -generic "TABLE_CHUNK_W=$opts(chunk_w)"
  lappend synth_cmd -generic "READ_PHASES=$opts(read_phases)"
  lappend synth_cmd -generic "TABLE_ROM_MODE=$opts(rom_mode)"
} elseif {$opts(top) eq "squarer_slice"} {
  lappend synth_cmd -generic "BASE_LIMBS=$base_limbs"
  lappend synth_cmd -generic "LIMB_W=$opts(limb_w)"
  lappend synth_cmd -generic "FOLD_FACTOR=$opts(fold_factor)"
}

puts "INFO: Running: $synth_cmd"
eval $synth_cmd

read_xdc [file join $opts(repo_root) aws cl_csail2019 build constraints ooc_clocks.xdc]
create_clock -name clk -period $opts(clk_period) [get_ports clk]
if {[llength [get_ports -quiet rst_n]] > 0} {
  set_false_path -from [get_ports rst_n]
}
if {$opts(use_f2_xdc) == 1} {
  read_xdc [file join $opts(repo_root) aws cl_csail2019 build constraints cl_synth_user.xdc]
  read_xdc [file join $opts(repo_root) aws cl_csail2019 build constraints cl_timing_user.xdc]
}

report_utilization -file [file join $rpt_dir util_synth.rpt]
report_utilization -hierarchical -hierarchical_depth 3 -file [file join $rpt_dir util_hier_synth.rpt]
report_timing_summary -delay_type max -max_paths 10 -file [file join $rpt_dir timing_synth.rpt]
write_checkpoint -force [file join $opts(out_dir) synth.dcp]

proc print_ooc_summary {stage clk_period} {
  set luts   [llength [get_cells -quiet -hierarchical -filter {PRIMITIVE_TYPE =~ CLB.LUT.*}]]
  set ffs    [llength [get_cells -quiet -hierarchical -filter {PRIMITIVE_TYPE =~ REGISTER.SDR.*}]]
  set dsps   [llength [get_cells -quiet -hierarchical -filter {REF_NAME == DSP48E2}]]
  set brams  [llength [get_cells -quiet -hierarchical -filter {PRIMITIVE_TYPE =~ BLOCKRAM.BRAM.*}]]
  set urams  [llength [get_cells -quiet -hierarchical -filter {PRIMITIVE_TYPE =~ BLOCKRAM.URAM.*}]]
  set paths  [get_timing_paths -max_paths 1 -nworst 1 -setup]
  set wns    "N/A"
  set fmax   "N/A"
  if {[llength $paths] > 0} {
    set slack [get_property SLACK [lindex $paths 0]]
    if {$slack ne ""} {
      set wns [format "%.3f" $slack]
      set eff_period [expr {$clk_period - $slack}]
      if {$eff_period > 0.0} {
        set fmax [format "%.1f" [expr {1000.0 / $eff_period}]]
      }
    }
  }
  puts "=== OOC_SUMMARY stage=$stage LUT=$luts FF=$ffs DSP48E2=$dsps BRAM=$brams URAM=$urams CLK_NS=$clk_period WNS_NS=$wns FMAX_MHZ=$fmax ==="
}

print_ooc_summary "SYNTH" $opts(clk_period)

if {$opts(do_impl) == 1} {
  opt_design
  if {$opts(use_f2_xdc) == 1} {
    if {$opts(mod_bits) == 3072} {
      read_xdc [file join $opts(repo_root) aws cl_csail2019 build constraints small_shell_cl_pnr_user.xdc]
    } else {
      read_xdc [file join $opts(repo_root) aws cl_csail2019 build constraints ooc_small256_slr_pnr.xdc]
    }
  }
  place_design
  route_design
  report_utilization -file [file join $rpt_dir util_impl.rpt]
  report_utilization -hierarchical -hierarchical_depth 3 -file [file join $rpt_dir util_hier_impl.rpt]
  if {$opts(use_f2_xdc) == 1} {
    set f2_pbs [get_pblocks -quiet pblock_CL_SLR*]
    foreach pb $f2_pbs {
      set pb_name [get_property NAME $pb]
      set pb_cells [llength [get_cells -quiet -of_objects $pb]]
      puts "PBLOCK $pb_name CELLS=$pb_cells"
      report_utilization -pblocks $pb -file [file join $rpt_dir "pblock_${pb_name}_impl.rpt"]
    }
  }
  report_timing_summary -delay_type max -max_paths 10 -file [file join $rpt_dir timing_impl.rpt]
  write_checkpoint -force [file join $opts(out_dir) routed.dcp]
  print_ooc_summary "IMPL" $opts(clk_period)
}
