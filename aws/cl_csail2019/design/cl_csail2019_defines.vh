`ifndef CL_CSAIL2019_DEFINES_VH
`define CL_CSAIL2019_DEFINES_VH

// Top-level Custom Logic module name expected by AWS F2 HDK build scripts.
`ifndef CL_NAME
`define CL_NAME cl_csail2019
`endif

// Solver architectural configuration (can be overridden from HDK build defines)
`ifndef CSAIL_MOD_BITS
`define CSAIL_MOD_BITS 3072
`endif

`ifndef CSAIL_LIMB_W
`define CSAIL_LIMB_W 16
`endif

`ifndef CSAIL_REDUNDANT_BITS
`define CSAIL_REDUNDANT_BITS 1
`endif

`ifndef CSAIL_FOLD_FACTOR
`define CSAIL_FOLD_FACTOR 6
`endif

`ifndef CSAIL_TABLE_CHUNK_W
`define CSAIL_TABLE_CHUNK_W 9
`endif

`ifndef CSAIL_READ_PHASES
`define CSAIL_READ_PHASES 4
`endif

`ifndef CSAIL_TABLE_ROM_MODE
`define CSAIL_TABLE_ROM_MODE 1'b0
`endif

`ifndef CSAIL_MEM_DIR
`define CSAIL_MEM_DIR "."
`endif

`ifndef CSAIL_CLK_CFG_ID
`define CSAIL_CLK_CFG_ID 4'd0
`endif

`endif // CL_CSAIL2019_DEFINES_VH
