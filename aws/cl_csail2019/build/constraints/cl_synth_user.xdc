# Synthesis constraints for cl_csail2019 (AWS EC2 F2 / XCVU47P).
#
# Note: Async reset synchronizer flip-flops (rst_main_n_sync_q in cl_csail2019.sv)
# already carry `(* async_reg = "true", shreg_extract = "no" *)` in RTL, so no
# conditional Tcl lookup is required here under strict read_xdc parsing.
#
# KEEP_HIERARCHY is intentionally omitted on limb_mul_dsp48 and tdp_ram_slice so
# Vivado packs PREG into DSP48E2 and OREG_A/B into URAM288 / RAMB36E2.
