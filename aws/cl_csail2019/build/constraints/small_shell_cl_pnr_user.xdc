# Multi-SLR Physical Floorplanning Constraints for AWS EC2 F2 Small Shell (XCVU47P).
# Legal Small Shell child pblock ranges copied verbatim from AWS F2 HDK
# cl_dram_hbm_dma/build/constraints/small_shell_cl_pnr_user.xdc to avoid HDPR-23
# overlap with static shell regions, combined with URAM-aligned SLR bit-slice anchoring:
#   SLR0: URAM slices [0..13] (126), cols [0..62],   tiles [0..10],  state_slr0_q, wr_stage_slr0_q
#   SLR1: u_ocl_regs, URAM [14..27] (126), cols [63..125], tiles [11..20], state_mid_q, state_slr1_q, hi/lo_limbs_slr1_q, wr_stage_slr1_q
#   SLR2: URAM slices [28..42] (135), cols [126..191], tiles [21..47] + u_top_mul, state_slr2_q, wr_stage_slr2_q

###############################################################################
# Child Pblock in SLR2
###############################################################################
create_pblock pblock_CL_SLR2
resize_pblock pblock_CL_SLR2 -add {CLOCKREGION_X0Y8:CLOCKREGION_X7Y11}
set_property parent pblock_CL [get_pblocks pblock_CL_SLR2]

###############################################################################
# Child Pblock in SLR1 (Small Shell OCL side; exact legal non-static CRs)
###############################################################################
create_pblock pblock_CL_SLR1
resize_pblock pblock_CL_SLR1 -add {CLOCKREGION_X0Y4:CLOCKREGION_X3Y7}
resize_pblock pblock_CL_SLR1 -add {CLOCKREGION_X5Y4:CLOCKREGION_X5Y7}
resize_pblock pblock_CL_SLR1 -add {CLOCKREGION_X4Y6:CLOCKREGION_X4Y7}
resize_pblock pblock_CL_SLR1 -add {CLOCKREGION_X4Y4:CLOCKREGION_X4Y4}
resize_pblock pblock_CL_SLR1 -add {SLICE_X122Y300:SLICE_X145Y359 \
                                   DSP48E2_X16Y114:DSP48E2_X19Y137 \
                                   RAMB18_X9Y120:RAMB18_X9Y143 \
                                   RAMB36_X9Y60:RAMB36_X9Y71 \
                                   URAM288_X2Y80:URAM288_X2Y95}
resize_pblock pblock_CL_SLR1 -add {RAMB18_X8Y120:RAMB18_X8Y143 \
                                   RAMB36_X8Y60:RAMB36_X8Y71}
set_property SNAPPING_MODE ON [get_pblocks pblock_CL_SLR1]
set_property parent pblock_CL [get_pblocks pblock_CL_SLR1]

###############################################################################
# Child Pblock in SLR0 (exact legal non-static CRs)
###############################################################################
create_pblock pblock_CL_SLR0
resize_pblock pblock_CL_SLR0 -add {CLOCKREGION_X0Y0:CLOCKREGION_X3Y3}
resize_pblock pblock_CL_SLR0 -add {CLOCKREGION_X4Y0:CLOCKREGION_X7Y0}
resize_pblock pblock_CL_SLR0 -add {CLOCKREGION_X4Y3:CLOCKREGION_X4Y3}
resize_pblock pblock_CL_SLR0 -add {CLOCKREGION_X6Y1:CLOCKREGION_X6Y1}
resize_pblock pblock_CL_SLR0 -add {CLOCKREGION_X5Y1:CLOCKREGION_X5Y3}
resize_pblock pblock_CL_SLR0 -add {SLICE_X120Y120:SLICE_X145Y179 \
                                   DSP48E2_X16Y42:DSP48E2_X19Y65 \
                                   RAMB18_X8Y48:RAMB18_X9Y71 \
                                   RAMB36_X8Y24:RAMB36_X9Y35 \
                                   URAM288_X2Y32:URAM288_X2Y47}
resize_pblock pblock_CL_SLR0 -add {SLICE_X118Y60:SLICE_X145Y119 \
                                   DSP48E2_X16Y18:DSP48E2_X19Y41 \
                                   RAMB18_X8Y24:RAMB18_X9Y47 \
                                   RAMB36_X8Y12:RAMB36_X9Y23 \
                                   URAM288_X2Y16:URAM288_X2Y31}
resize_pblock pblock_CL_SLR0 -add {SLICE_X206Y60:SLICE_X219Y119 \
                                   DSP48E2_X30Y18:DSP48E2_X30Y41 \
                                   RAMB18_X12Y24:RAMB18_X12Y47 \
                                   RAMB36_X12Y12:RAMB36_X12Y23}
resize_pblock pblock_CL_SLR0 -add {SLICE_X221Y60:SLICE_X232Y119 \
                                   DSP48E2_X31Y18:DSP48E2_X31Y41 \
                                   RAMB18_X13Y24:RAMB18_X13Y47 \
                                   RAMB36_X13Y12:RAMB36_X13Y23 \
                                   BUFG_GT_X1Y24:BUFG_GT_X1Y47 \
                                   BUFG_GT_SYNC_X1Y15:BUFG_GT_SYNC_X1Y29 \
                                   GTYE4_COMMON_X1Y1:GTYE4_COMMON_X1Y1 \
                                   GTYE4_CHANNEL_X1Y4:GTYE4_CHANNEL_X1Y7}
set_property parent pblock_CL [get_pblocks pblock_CL_SLR0]

###############################################################################
# Module & URAM-Aligned SLR Bit-Slice Mapping
# Anchor u_ocl_regs in SLR1 (Small Shell OCL side), align the 387 URAM288
# primitives with exact matching col_compressor / register / squarer-tile
# hierarchies, and co-locate each replicated state_slr*_q bank in its SLR.
# Using hierarchical module anchors (u_col_sum, u_lo_sum, u_hi_sum, u_mul)
# avoids splitting merged leaf LUT/CARRY8 cones across SLR boundaries.
###############################################################################
add_cells_to_pblock [get_pblocks pblock_CL_SLR1] [get_cells -hier -regexp {.*(u_ocl_regs|u_ocl_cdc)$}]

# Exact URAM288 bit-slice anchoring (126 / 126 / 135 at READ_PHASES=4; 144-bit / 9-limb aligned)
add_cells_to_pblock [get_pblocks pblock_CL_SLR0] [get_cells -hier -regexp -filter {REF_NAME == URAM288} {.*gen_slice\[([0-9]|1[0-3])\]\.u_slice.*}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR1] [get_cells -hier -regexp -filter {REF_NAME == URAM288} {.*gen_slice\[(1[4-9]|2[0-7])\]\.u_slice.*}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR2] [get_cells -hier -regexp -filter {REF_NAME == URAM288} {.*gen_slice\[(2[89]|3[0-9]|4[0-2])\]\.u_slice.*}]

# Exact URAM-aligned reducer column compressors (0..62 / 63..125 / 126..191)
add_cells_to_pblock [get_pblocks pblock_CL_SLR0] [get_cells -hier -regexp {.*gen_col\[([0-9]|[1-5][0-9]|6[0-2])\]\.u_col_sum$}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR1] [get_cells -hier -regexp {.*gen_col\[(6[3-9]|[7-9][0-9]|1[01][0-9]|12[0-5])\]\.u_col_sum$}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR2] [get_cells -hier -regexp {.*gen_col\[(12[6-9]|1[3-8][0-9]|19[01])\]\.u_col_sum$}]

# Companion leaf CARRY8 anchors prevent Vivado from splitting lifted carry chains across pblocks
add_cells_to_pblock [get_pblocks pblock_CL_SLR0] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME == CARRY8} {.*gen_col\[([0-9]|[1-5][0-9]|6[0-2])\]\.u_col_sum/.*}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR1] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME == CARRY8} {.*gen_col\[(6[3-9]|[7-9][0-9]|1[01][0-9]|12[0-5])\]\.u_col_sum/.*}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR2] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME == CARRY8} {.*gen_col\[(12[6-9]|1[3-8][0-9]|19[01])\]\.u_col_sum/.*}]

# Matching per-column registers + per-SLR replicated state_slr*_q banks, write stages & control pipelines
# Leading '/' anchors standalone register names so m_q_reg never matches grp_sum_q_reg.
add_cells_to_pblock [get_pblocks pblock_CL_SLR0] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME =~ "FD.*"} {.*/((partial_col_q|acc_q|x_lo_q|a_lo_q)_reg(_n_0_)?\[([0-9]|[1-5][0-9]|6[0-2])\]|[^/]*_slr0(_d)?_[qr]_reg).*}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR1] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME =~ "FD.*"} {.*/((partial_col_q|acc_q|x_lo_q|a_lo_q)_reg(_n_0_)?\[(6[3-9]|[7-9][0-9]|1[01][0-9]|12[0-5])\]|[^/]*_slr1(_d)?_[qr]_reg|(state_mid_q|state_rd_grp_q|state_rd_grp_sel_q|state_rd_oob_q|lo_spill_q|rst_n_core_q|iter_phase_q|FSM_onehot_fsm_state_q|fsm_state_q|m_q|sub_q)_reg).*}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR2] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME =~ "FD.*"} {.*/((partial_col_q|acc_q|x_lo_q|a_lo_q)_reg(_n_0_)?\[(12[6-9]|1[3-8][0-9]|19[0-2])\]|[^/]*_slr2(_d)?_[qr]_reg|(top_prod_s[23]_q|p_top_col_q|d0_s[0-4]_q)_reg).*}]

# Balanced squarer tiles anchored at module hierarchy (matches limbs_in_slr{0,1,2})
add_cells_to_pblock [get_pblocks pblock_CL_SLR0] [get_cells -hier -regexp {.*gen_tile\[([0-9]|10)\]\.(u_lo_sum|u_hi_sum|gen_mul\[[0-9]+\]\.u_mul)$}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR0] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME =~ "FD.*"} {.*gen_tile\[([0-9]|10)\]\.(is_(lo|hi)_s[01]_q|p_(lo|hi)_col_q)_reg.*}]

add_cells_to_pblock [get_pblocks pblock_CL_SLR1] [get_cells -hier -regexp {.*gen_tile\[(1[1-9]|20)\]\.(u_lo_sum|u_hi_sum|gen_mul\[[0-9]+\]\.u_mul)$}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR1] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME =~ "FD.*"} {.*gen_tile\[(1[1-9]|20)\]\.(is_(lo|hi)_s[01]_q|p_(lo|hi)_col_q)_reg.*}]

add_cells_to_pblock [get_pblocks pblock_CL_SLR2] [get_cells -hier -regexp {.*(gen_tile\[(2[1-9]|3[0-9]|4[0-7])\]\.(u_lo_sum|u_hi_sum|gen_mul\[[0-9]+\]\.u_mul)|u_top_mul)$}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR2] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME =~ "FD.*"} {.*gen_tile\[(2[1-9]|3[0-9]|4[0-7])\]\.(is_(lo|hi)_s[01]_q|p_(lo|hi)_col_q)_reg.*}]

# Center clk_core global clock root in SLR1 so the MMCM placed in SLR0 distributes
# symmetrically across SLR0/SLR1/SLR2 (reduces Run 11's -0.38 to -0.48 ns skew).
set_property USER_CLOCK_ROOT X3Y5 [get_nets -of_objects [get_pins -hier -regexp {.*u_clk_core_gen/u_clk_core_bufg/O}]]
