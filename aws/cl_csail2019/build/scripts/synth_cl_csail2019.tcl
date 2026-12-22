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
  ${src_post_enc_dir}/axi_lite_cdc_bridge.sv \
  ${src_post_enc_dir}/cl_core_clk_gen.sv \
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

# NOTE: By default (CSAIL_USE_CORE_MMCM=1), cl_core_clk_gen instantiates an
# MMCME4_ADV driven by the shell's fixed 100 MHz clk_hbm_ref to generate a
# self-locking 200.0 MHz clk_core, bridged from clk_main_a0 (250 MHz) OCL BAR0
# via axi_lite_cdc_bridge. No AWS_CLK_GEN XCI or runtime fpga_clkgen init is needed.

# Common AWS F2 HDK footer
source ${HDK_SHELL_DIR}/build/scripts/synth_cl_footer.tcl
