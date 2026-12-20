# AWS EC2 F2 HDK Custom Logic synthesis script for cl_csail2019.
# Invoked by build_all.tcl (via aws_build_dcp_from_cl.py) after encrypt.tcl.

# Common AWS F2 HDK header
source ${HDK_SHELL_DIR}/build/scripts/synth_cl_header.tcl

###############################################################################
print "Reading cl_csail2019 staged SystemVerilog sources"
###############################################################################
read_verilog -sv [list \
  ${src_post_enc_dir}/csail2019_pkg.sv \
  ${src_post_enc_dir}/limb_mul_dsp48.sv \
  ${src_post_enc_dir}/col_compressor.sv \
  ${src_post_enc_dir}/tdp_ram_slice.sv \
  ${src_post_enc_dir}/reduction_table_bank.sv \
  ${src_post_enc_dir}/squarer_slice.sv \
  ${src_post_enc_dir}/horner_reducer.sv \
  ${src_post_enc_dir}/csail2019_solver_core.sv \
  ${src_post_enc_dir}/csail2019_ocl_regs.sv \
  ${src_post_enc_dir}/csail2019_ocl_top.sv \
  ${src_post_enc_dir}/cl_csail2019.sv \
]

###############################################################################
print "Reading user constraints"
###############################################################################
read_xdc [list \
  ${constraints_dir}/cl_synth_user.xdc \
  ${constraints_dir}/cl_timing_user.xdc \
]

set_property PROCESSING_ORDER LATE [get_files cl_synth_user.xdc]
set_property PROCESSING_ORDER LATE [get_files cl_timing_user.xdc]

###############################################################################
print "Starting synthesizing customer design ${CL}"
###############################################################################
update_compile_order -fileset sources_1

synth_design -mode out_of_context \
             -top ${CL} \
             -verilog_define XSDB_SLV_DIS \
             -part ${DEVICE_TYPE} \
             -keep_equivalent_registers

# NOTE: cl_csail2019 runs on clk_main_a0 (250 MHz) without AWS_CLK_GEN.
# If enabling a custom clk_core clock recipe (>250 MHz), add AWS_CLK_GEN XCI
# here and pass --aws_clk_gen / --clock_recipe_* to aws_build_dcp_from_cl.py.

# Common AWS F2 HDK footer
source ${HDK_SHELL_DIR}/build/scripts/synth_cl_footer.tcl
