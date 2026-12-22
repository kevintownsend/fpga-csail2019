# Timing exception constraints for cl_csail2019 (AWS EC2 F2 / XCVU47P).
# Primary clk_main_a0 (250 MHz), rst_main_n, and OCL constraints are supplied by the
# AWS F2 Shell (or ooc_clocks.xdc during standalone out-of-context verification).

# Note: cl_sh_status_vled is a shell-side pin (not a top-level port) with no failing paths.
# Note: No multicycle/false paths are placed on u_ocl_regs -> core write strobes
# because csail2019_ocl_regs already registers a 1-cycle wr_exec_q/rd_exec_q stage.
