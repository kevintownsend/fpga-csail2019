`timescale 1ns/1ps

`include "cl_csail2019_defines.vh"
`include "cl_id_defines.vh"

// Top-level AWS EC2 F2 Small Shell Custom Logic wrapper for the CSAIL 2019 solver.
// Connects only OCL AXI4-Lite (BAR0), clk_main_a0/rst_main_n, PCI IDs, and virtual LEDs;
// all unused shell interfaces are tied off per AWS F2 HDK (`f2` branch) conventions.
module cl_csail2019 #(
    parameter int EN_DDR = 0,
    parameter int EN_HBM = 0
) (
    `include "cl_ports.vh"
);

  // 2-FF active-low reset synchronizer for clk_main_a0 (declared before unused_ddr_template.inc).
  (* async_reg = "true", shreg_extract = "no" *) logic [1:0] rst_main_n_sync_q;
  logic rst_main_n_sync;

  always_ff @(posedge clk_main_a0 or negedge rst_main_n) begin
    if (!rst_main_n) begin
      rst_main_n_sync_q <= 2'b00;
    end else begin
      rst_main_n_sync_q <= {rst_main_n_sync_q[0], 1'b1};
    end
  end

  assign rst_main_n_sync = rst_main_n_sync_q[1];

  // Tie off unused AWS F2 Small Shell interfaces using official HDK templates.
  `include "unused_flr_template.inc"
  `include "unused_ddr_template.inc"
  `include "unused_cl_sda_template.inc"
  `include "unused_dma_pcis_template.inc"
  `include "unused_pcim_template.inc"
  `include "unused_apppf_irq_template.inc"

  // PCIe identification and global status signals expected by AWS Shell and host runtime.
  assign cl_sh_id0     = `CL_SH_ID0;
  assign cl_sh_id1     = `CL_SH_ID1;
  assign cl_sh_status0 = 32'b0;
  assign cl_sh_status1 = 32'b0;
  assign cl_sh_status2 = 32'b0;

  // Remaining PCIM outputs not covered by unused_pcim_template.inc.
  assign cl_sh_pcim_awburst = 2'b0;
  assign cl_sh_pcim_awcache = 4'b0;
  assign cl_sh_pcim_awlock  = 1'b0;
  assign cl_sh_pcim_awprot  = 3'b0;
  assign cl_sh_pcim_awqos   = 4'b0;
  assign cl_sh_pcim_wid     = 16'b0;
  assign cl_sh_pcim_wuser   = 64'b0;
  assign cl_sh_pcim_arburst = 2'b0;
  assign cl_sh_pcim_arcache = 4'b0;
  assign cl_sh_pcim_arlock  = 1'b0;
  assign cl_sh_pcim_arprot  = 3'b0;
  assign cl_sh_pcim_arqos   = 4'b0;

  // Unused virtual JTAG, HBM APB monitor, and direct PCIe EP/RP outputs.
  assign tdo = 1'b0;

  assign hbm_apb_paddr_1   = 22'b0;
  assign hbm_apb_pprot_1   = 3'b0;
  assign hbm_apb_psel_1    = 1'b0;
  assign hbm_apb_penable_1 = 1'b0;
  assign hbm_apb_pwrite_1  = 1'b0;
  assign hbm_apb_pwdata_1  = 32'b0;
  assign hbm_apb_pstrb_1   = 4'b0;
  assign hbm_apb_pready_1  = 1'b0;
  assign hbm_apb_prdata_1  = 32'b0;
  assign hbm_apb_pslverr_1 = 1'b0;

  assign hbm_apb_paddr_0   = 22'b0;
  assign hbm_apb_pprot_0   = 3'b0;
  assign hbm_apb_psel_0    = 1'b0;
  assign hbm_apb_penable_0 = 1'b0;
  assign hbm_apb_pwrite_0  = 1'b0;
  assign hbm_apb_pwdata_0  = 32'b0;
  assign hbm_apb_pstrb_0   = 4'b0;
  assign hbm_apb_pready_0  = 1'b0;
  assign hbm_apb_prdata_0  = 32'b0;
  assign hbm_apb_pslverr_0 = 1'b0;

  assign PCIE_EP_TXP    = 8'b0;
  assign PCIE_EP_TXN    = 8'b0;
  assign PCIE_RP_PERSTN = 1'b0;
  assign PCIE_RP_TXP    = 8'b0;
  assign PCIE_RP_TXN    = 8'b0;

  logic _unused_cl_signals;
  assign _unused_cl_signals = &{
    1'b0,
    EN_DDR[0],
    EN_HBM[0],
    sh_cl_status_vdip
  };

  // NOTE: Currently runs both OCL and the solver core on clk_main_a0 (250 MHz).
  // When inserting AWS_CLK_GEN for a dedicated clk_core domain, place CDC bridges
  // between csail2019_ocl_regs (clk_main_a0) and csail2019_solver_core (clk_core).
  csail2019_ocl_top #(
      .MOD_BITS       (`CSAIL_MOD_BITS),
      .LIMB_W         (`CSAIL_LIMB_W),
      .REDUNDANT_BITS (`CSAIL_REDUNDANT_BITS),
      .FOLD_FACTOR    (`CSAIL_FOLD_FACTOR),
      .TABLE_CHUNK_W  (`CSAIL_TABLE_CHUNK_W),
      .READ_PHASES    (`CSAIL_READ_PHASES),
      .TABLE_ROM_MODE (`CSAIL_TABLE_ROM_MODE),
      .MEM_DIR        (`CSAIL_MEM_DIR),
      .CLK_CFG_ID     (`CSAIL_CLK_CFG_ID)
  ) u_ocl_top (
      .clk           (clk_main_a0),
      .rst_n         (rst_main_n_sync),
      .s_axi_awvalid (ocl_cl_awvalid),
      .s_axi_awaddr  (ocl_cl_awaddr),
      .s_axi_awready (cl_ocl_awready),
      .s_axi_wvalid  (ocl_cl_wvalid),
      .s_axi_wdata   (ocl_cl_wdata),
      .s_axi_wstrb   (ocl_cl_wstrb),
      .s_axi_wready  (cl_ocl_wready),
      .s_axi_bvalid  (cl_ocl_bvalid),
      .s_axi_bresp   (cl_ocl_bresp),
      .s_axi_bready  (ocl_cl_bready),
      .s_axi_arvalid (ocl_cl_arvalid),
      .s_axi_araddr  (ocl_cl_araddr),
      .s_axi_arready (cl_ocl_arready),
      .s_axi_rvalid  (cl_ocl_rvalid),
      .s_axi_rdata   (cl_ocl_rdata),
      .s_axi_rresp   (cl_ocl_rresp),
      .s_axi_rready  (ocl_cl_rready),
      .status_vled   (cl_sh_status_vled)
  );

endmodule
