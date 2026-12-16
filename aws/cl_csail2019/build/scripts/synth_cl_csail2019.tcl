# AWS EC2 F2 HDK Custom Logic synthesis script for cl_csail2019.
# Invoked by aws_build_dcp_from_cl.py after encrypt.tcl populates $src_post_enc_dir.

if {[info exists ::env(CL_DIR)] && $::env(CL_DIR) ne ""} {
  set cl_dir $::env(CL_DIR)
} else {
  set cl_dir [file normalize [file join [file dirname [info script]] .. ..]]
}

if {[info exists ::env(HDK_SHELL_DIR)] && $::env(HDK_SHELL_DIR) ne ""} {
  set hdk_shell_dir $::env(HDK_SHELL_DIR)
} elseif {[info exists ::env(HDK_COMMON_DIR)] && $::env(HDK_COMMON_DIR) ne ""} {
  set hdk_shell_dir [file join $::env(HDK_COMMON_DIR) shell_stable]
} else {
  puts stderr "ERROR: HDK_SHELL_DIR / HDK_COMMON_DIR is not set (source hdk_setup.sh first)"
  exit 1
}

source [file join $hdk_shell_dir build scripts synth_cl_header.tcl]

if {![info exists src_post_enc_dir]} {
  set src_post_enc_dir [file join $cl_dir build src_post_encryption]
}

puts "INFO: Reading staged SystemVerilog sources from $src_post_enc_dir"
set sv_files [list \
  csail2019_pkg.sv \
  limb_mul_dsp48.sv \
  col_compressor.sv \
  tdp_ram_slice.sv \
  reduction_table_bank.sv \
  squarer_slice.sv \
  horner_reducer.sv \
  csail2019_solver_core.sv \
  csail2019_ocl_regs.sv \
  csail2019_ocl_top.sv \
  cl_csail2019.sv \
]

foreach sv $sv_files {
  read_verilog -sv [file join $src_post_enc_dir $sv]
}

puts "INFO: Reading cl_csail2019 synthesis and timing constraints"
read_xdc [file join $cl_dir build constraints cl_synth_user.xdc]
read_xdc [file join $cl_dir build constraints cl_timing_user.xdc]

# NOTE: cl_csail2019 runs on clk_main_a0 (250 MHz) without AWS_CLK_GEN.
# If enabling a custom clk_core clock recipe (>250 MHz), add AWS_CLK_GEN XCI
# here and pass --aws_clk_gen / clock recipe options to aws_build_dcp_from_cl.py.

source [file join $hdk_shell_dir build scripts synth_cl_footer.tcl]
