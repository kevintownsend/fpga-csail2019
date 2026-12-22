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

  // Clocking & OCL-to-core integration:
  // When CSAIL_USE_CORE_MMCM=1 (default), derives 200.0 MHz clk_core from the
  // shell's fixed 100 MHz clk_hbm_ref and bridges BAR0 OCL AXI4-Lite across domains.
  // When CSAIL_USE_CORE_MMCM=0, runs directly on clk_main_a0 (250 MHz).
  logic        core_clk;
  logic        core_rst_n;
  logic        core_axi_awvalid;
  logic [31:0] core_axi_awaddr;
  logic        core_axi_awready;
  logic        core_axi_wvalid;
  logic [31:0] core_axi_wdata;
  logic [3:0]  core_axi_wstrb;
  logic        core_axi_wready;
  logic        core_axi_bvalid;
  logic [1:0]  core_axi_bresp;
  logic        core_axi_bready;
  logic        core_axi_arvalid;
  logic [31:0] core_axi_araddr;
  logic        core_axi_arready;
  logic        core_axi_rvalid;
  logic [31:0] core_axi_rdata;
  logic [1:0]  core_axi_rresp;
  logic        core_axi_rready;
  logic [15:0] status_vled_core;

  generate
    if (`CSAIL_USE_CORE_MMCM != 0) begin : gen_core_mmcm
      logic core_mmcm_locked;
      logic _unused_mmcm_locked;
      assign _unused_mmcm_locked = core_mmcm_locked;

      cl_core_clk_gen #(
          .CLKIN_PERIOD (10.000),
          .MMCM_MULT    (`CSAIL_CORE_MMCM_MULT),
          .MMCM_DIV     (`CSAIL_CORE_MMCM_DIV)
      ) u_clk_core_gen (
          .clk_in          (clk_hbm_ref),
          .clk_bypass      (clk_main_a0),
          .rst_main_n_sync (rst_main_n),
          .clk_core        (core_clk),
          .rst_core_n      (core_rst_n),
          .locked          (core_mmcm_locked)
      );

      (* keep_hierarchy = "yes" *) axi_lite_cdc_bridge u_ocl_cdc (
          .s_clk         (clk_main_a0),
          .s_rst_n       (rst_main_n_sync),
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
          .m_clk         (core_clk),
          .m_rst_n       (core_rst_n),
          .m_axi_awvalid (core_axi_awvalid),
          .m_axi_awaddr  (core_axi_awaddr),
          .m_axi_awready (core_axi_awready),
          .m_axi_wvalid  (core_axi_wvalid),
          .m_axi_wdata   (core_axi_wdata),
          .m_axi_wstrb   (core_axi_wstrb),
          .m_axi_wready  (core_axi_wready),
          .m_axi_bvalid  (core_axi_bvalid),
          .m_axi_bresp   (core_axi_bresp),
          .m_axi_bready  (core_axi_bready),
          .m_axi_arvalid (core_axi_arvalid),
          .m_axi_araddr  (core_axi_araddr),
          .m_axi_arready (core_axi_arready),
          .m_axi_rvalid  (core_axi_rvalid),
          .m_axi_rdata   (core_axi_rdata),
          .m_axi_rresp   (core_axi_rresp),
          .m_axi_rready  (core_axi_rready)
      );

      (* async_reg = "true", shreg_extract = "no" *) logic [15:0] vled_sync0_q;
      (* async_reg = "true", shreg_extract = "no" *) logic [15:0] vled_sync1_q;

      always_ff @(posedge clk_main_a0) begin
        if (!rst_main_n_sync) begin
          vled_sync0_q <= 16'b0;
          vled_sync1_q <= 16'b0;
        end else begin
          vled_sync0_q <= status_vled_core;
          vled_sync1_q <= vled_sync0_q;
        end
      end

      assign cl_sh_status_vled = vled_sync1_q;
    end else begin : gen_direct_main_clk
      assign core_clk         = clk_main_a0;
      assign core_rst_n       = rst_main_n_sync;
      assign core_axi_awvalid = ocl_cl_awvalid;
      assign core_axi_awaddr  = ocl_cl_awaddr;
      assign cl_ocl_awready   = core_axi_awready;
      assign core_axi_wvalid  = ocl_cl_wvalid;
      assign core_axi_wdata   = ocl_cl_wdata;
      assign core_axi_wstrb   = ocl_cl_wstrb;
      assign cl_ocl_wready    = core_axi_wready;
      assign cl_ocl_bvalid    = core_axi_bvalid;
      assign cl_ocl_bresp     = core_axi_bresp;
      assign core_axi_bready  = ocl_cl_bready;
      assign core_axi_arvalid = ocl_cl_arvalid;
      assign core_axi_araddr  = ocl_cl_araddr;
      assign cl_ocl_arready   = core_axi_arready;
      assign cl_ocl_rvalid    = core_axi_rvalid;
      assign cl_ocl_rdata     = core_axi_rdata;
      assign cl_ocl_rresp     = core_axi_rresp;
      assign core_axi_rready  = ocl_cl_rready;
      assign cl_sh_status_vled = status_vled_core;
    end
  endgenerate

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
      .clk           (core_clk),
      .rst_n         (core_rst_n),
      .s_axi_awvalid (core_axi_awvalid),
      .s_axi_awaddr  (core_axi_awaddr),
      .s_axi_awready (core_axi_awready),
      .s_axi_wvalid  (core_axi_wvalid),
      .s_axi_wdata   (core_axi_wdata),
      .s_axi_wstrb   (core_axi_wstrb),
      .s_axi_wready  (core_axi_wready),
      .s_axi_bvalid  (core_axi_bvalid),
      .s_axi_bresp   (core_axi_bresp),
      .s_axi_bready  (core_axi_bready),
      .s_axi_arvalid (core_axi_arvalid),
      .s_axi_araddr  (core_axi_araddr),
      .s_axi_arready (core_axi_arready),
      .s_axi_rvalid  (core_axi_rvalid),
      .s_axi_rdata   (core_axi_rdata),
      .s_axi_rresp   (core_axi_rresp),
      .s_axi_rready  (core_axi_rready),
      .status_vled   (status_vled_core)
  );

endmodule
