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

// Self-locking CL MMCM deriving clk_core (default 200.0 MHz: 100 * 12 / 6) from
// AWS F2 Shell's fixed 100 MHz clk_hbm_ref, with AXI4-Lite async CDC on OCL BAR0.
`ifndef CSAIL_USE_CORE_MMCM
`define CSAIL_USE_CORE_MMCM 1
`endif

`ifndef CSAIL_CORE_MMCM_MULT
`define CSAIL_CORE_MMCM_MULT 12.000
`endif

`ifndef CSAIL_CORE_MMCM_DIV
`define CSAIL_CORE_MMCM_DIV 6.000
`endif

`ifndef CSAIL_CLK_CFG_ID
`define CSAIL_CLK_CFG_ID ((`CSAIL_USE_CORE_MMCM != 0) ? 4'd1 : 4'd0)
`endif

`endif // CL_CSAIL2019_DEFINES_VH
