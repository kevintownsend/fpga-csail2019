# Out-of-context (OOC) Single-SLR Floorplan for small256 (MOD_BITS=256, M=4) on XCVU47P.
# Confines small256 (~1% of VU47P: 39 DSPs, 56 BRAMs) into SLR1 alongside the Small Shell
# OCL boundary to avoid artificial inter-SLR SLL penalties in small OOC verification.

create_pblock pblock_CL_SLR1
resize_pblock [get_pblocks pblock_CL_SLR1] -add {CLOCKREGION_X0Y4:CLOCKREGION_X7Y7}

add_cells_to_pblock [get_pblocks pblock_CL_SLR1] [get_cells -hier -filter {IS_PRIMITIVE == 1 && REF_NAME != GND && REF_NAME != VCC}]
