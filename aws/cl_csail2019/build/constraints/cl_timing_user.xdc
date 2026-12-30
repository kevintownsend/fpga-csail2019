# Timing exception constraints for cl_csail2019 (AWS EC2 F2 / XCVU47P).
# clk_main_a0 (250 MHz) and clk_hbm_ref (100 MHz) are supplied by the AWS F2 Shell
# (or generated_cl_clocks_aws.xdc during OOC synthesis). Vivado automatically derives
# clk_core (200 MHz) from clk_hbm_ref through u_clk_core_gen/u_clk_core_mmcm.
#
# Bound async CDC paths between clk_main_a0 (OCL BAR0) and clk_core (solver core)
# using -datapath_only (disables cross-domain hold checks and bounds payload skew).
set_max_delay -datapath_only \
  -from [get_clocks -of_objects [get_pins -hierarchical -regexp {.*u_ocl_cdc/s_clk}]] \
  -to   [get_clocks -of_objects [get_pins -hierarchical -regexp {.*u_ocl_cdc/m_clk}]] 3.500
set_max_delay -datapath_only \
  -from [get_clocks -of_objects [get_pins -hierarchical -regexp {.*u_ocl_cdc/m_clk}]] \
  -to   [get_clocks -of_objects [get_pins -hierarchical -regexp {.*u_ocl_cdc/s_clk}]] 3.500

# Async-assert reset synchronizer into clk_core domain (u_clk_core_gen/rst_core_n_sync_q_reg).
set_false_path -to [get_pins -hierarchical -regexp {.*u_clk_core_gen/rst_core_n_sync_q_reg.*/CLR}]

# Squarer operand paths get 2 clk_core cycles. slice_m_slr*_q is loaded READ_PHASES + 1 cycles before its operands
# are used, and PH_STATE_SETTLE adds a cycle after state_slr*_q changes; both only drive squarer Stage 0.
# squarer_slice.sv models this exception in simulation (settling_slr*), so keep the two in step.
set_multicycle_path -setup 2 \
  -from [get_cells -hierarchical -regexp {.*u_solver_core/(u_squarer/slice_m|state)_slr[0-2]_q_reg.*}]
set_multicycle_path -hold 1 \
  -from [get_cells -hierarchical -regexp {.*u_solver_core/(u_squarer/slice_m|state)_slr[0-2]_q_reg.*}]

# Note: cl_sh_status_vled is synchronized via 2-FF async_reg stages (vled_sync0/1_q).
# Note: No multicycle/false paths are placed on u_ocl_regs -> core write strobes
# because csail2019_ocl_regs already registers a 1-cycle wr_exec_q/rd_exec_q stage.
