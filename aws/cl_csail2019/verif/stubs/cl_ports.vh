// Standalone simulation/lint stub matching AWS F2 HDK cl_ports.vh interface subset.
// Production AWS HDK builds use $HDK_DIR/common/shell_stable/design/interfaces/cl_ports.vh.
    input  logic        clk_main_a0,
    input  logic        rst_main_n,

    output logic [31:0] cl_sh_id0,
    output logic [31:0] cl_sh_id1,

    input  logic [15:0] sh_cl_status_vdip,
    output logic [15:0] cl_sh_status_vled,

    // OCL AXI4-Lite Slave (AppPF BAR0)
    input  logic        ocl_cl_awvalid,
    input  logic [31:0] ocl_cl_awaddr,
    output logic        cl_ocl_awready,
    input  logic        ocl_cl_wvalid,
    input  logic [31:0] ocl_cl_wdata,
    input  logic [3:0]  ocl_cl_wstrb,
    output logic        cl_ocl_wready,
    output logic        cl_ocl_bvalid,
    output logic [1:0]  cl_ocl_bresp,
    input  logic        ocl_cl_bready,
    input  logic        ocl_cl_arvalid,
    input  logic [31:0] ocl_cl_araddr,
    output logic        cl_ocl_arready,
    output logic        cl_ocl_rvalid,
    output logic [31:0] cl_ocl_rdata,
    output logic [1:0]  cl_ocl_rresp,
    input  logic        ocl_cl_rready
