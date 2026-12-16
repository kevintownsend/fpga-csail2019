# Multi-SLR Physical Floorplanning Constraints for AWS EC2 F2 Small Shell (XCVU47P).
# Production 3072-bit pure-XDC spatial bit-slice co-location across SLR0/SLR1/SLR2:
#   SLR0: CLOCKREGION_X0Y0:CLOCKREGION_X7Y3  (2880 DSP48E2, 320 URAM288)
#         tiles [0..10], columns [0..63] + per-col regs, URAM slices [0..14]  (270 URAM288)
#   SLR1: CLOCKREGION_X0Y4:CLOCKREGION_X7Y7  (3072 DSP48E2, 320 URAM288) - hosts Small Shell OCL
#         u_ocl_regs, tiles [11..20], columns [64..127] + per-col regs, URAM slices [15..28] (252 URAM288)
#   SLR2: CLOCKREGION_X0Y8:CLOCKREGION_X7Y11 (3072 DSP48E2, 320 URAM288) - freed by Small Shell
#         tiles [21..47], columns [128..191] + per-col regs, URAM slices [29..42] (252 URAM288)
#
# NOTE: For 3072-bit closure >=250 MHz across SLR boundaries, explicit SLR-crossing register
# stages should also be inserted between squarer_slice and horner_reducer / on state_q broadcast
# if place_design reveals SLL slack limits on inter-SLR nets.

create_pblock pblock_CL_SLR0
resize_pblock [get_pblocks pblock_CL_SLR0] -add {CLOCKREGION_X0Y0:CLOCKREGION_X7Y3}
set_property PARENT [get_pblocks pblock_CL] [get_pblocks pblock_CL_SLR0]

create_pblock pblock_CL_SLR1
resize_pblock [get_pblocks pblock_CL_SLR1] -add {CLOCKREGION_X0Y4:CLOCKREGION_X7Y7}
set_property PARENT [get_pblocks pblock_CL] [get_pblocks pblock_CL_SLR1]

create_pblock pblock_CL_SLR2
resize_pblock [get_pblocks pblock_CL_SLR2] -add {CLOCKREGION_X0Y8:CLOCKREGION_X7Y11}
set_property PARENT [get_pblocks pblock_CL] [get_pblocks pblock_CL_SLR2]

# Anchor AXI4-Lite OCL register bank into SLR1 next to the Small Shell OCL boundary.
add_cells_to_pblock [get_pblocks pblock_CL_SLR1] [get_cells -hier -filter {IS_PRIMITIVE == 1 && REF_NAME != GND && REF_NAME != VCC && NAME =~ *u_ocl_regs/*}]

# Spatially co-locate squarer tiles, Horner column compressors, per-column registers, and URAM slices.
add_cells_to_pblock [get_pblocks pblock_CL_SLR0] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME != GND && REF_NAME != VCC} {.*(gen_tile\[([0-9]|10)\]|gen_col\[([0-9]|[1-5][0-9]|6[0-3])\]\.u_col_sum|(partial_col_q|acc_q|x_lo_q)_reg(_n_0_)?\[([0-9]|[1-5][0-9]|6[0-3])\]|gen_slice\[([0-9]|1[0-4])\]\.u_slice).*}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR1] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME != GND && REF_NAME != VCC} {.*(gen_tile\[(1[1-9]|20)\]|gen_col\[(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\]\.u_col_sum|(partial_col_q|acc_q|x_lo_q)_reg(_n_0_)?\[(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\]|gen_slice\[(1[5-9]|2[0-8])\]\.u_slice).*}]
add_cells_to_pblock [get_pblocks pblock_CL_SLR2] [get_cells -hier -regexp -filter {IS_PRIMITIVE == 1 && REF_NAME != GND && REF_NAME != VCC} {.*(gen_tile\[(2[1-9]|3[0-9]|4[0-7])\]|gen_col\[(12[89]|1[3-8][0-9]|19[01])\]\.u_col_sum|(partial_col_q|acc_q|x_lo_q)_reg(_n_0_)?\[(12[89]|1[3-8][0-9]|19[01])\]|gen_slice\[(29|3[0-9]|4[0-2])\]\.u_slice).*}]
