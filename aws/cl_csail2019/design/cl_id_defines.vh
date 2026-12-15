`ifndef CL_ID_DEFINES_VH
`define CL_ID_DEFINES_VH

// PCI Device ID (bits [31:16]) and Vendor ID (bits [15:0]: 0x1D0F = Amazon)
`ifndef CL_SH_ID0
`define CL_SH_ID0 32'hF019_1D0F
`endif

// PCI Subsystem ID (bits [31:16]) and Subsystem Vendor ID (bits [15:0])
`ifndef CL_SH_ID1
`define CL_SH_ID1 32'h1D51_FEDC
`endif

`endif // CL_ID_DEFINES_VH
