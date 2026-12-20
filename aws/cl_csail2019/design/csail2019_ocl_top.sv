`timescale 1ns/1ps
// Portable wrapper binding csail2019_ocl_regs (AXI4-Lite BAR0 slave) to csail2019_solver_core.
module csail2019_ocl_top #(
    parameter int         MOD_BITS        = csail2019_pkg::DEFAULT_MOD_BITS,
    parameter int         LIMB_W          = csail2019_pkg::DEFAULT_LIMB_W,
    parameter int         REDUNDANT_BITS  = csail2019_pkg::DEFAULT_REDUNDANT_BITS,
    parameter int         FOLD_FACTOR     = csail2019_pkg::DEFAULT_FOLD_FACTOR,
    parameter int         TABLE_CHUNK_W   = csail2019_pkg::DEFAULT_TABLE_CHUNK_W,
    parameter int         READ_PHASES     = csail2019_pkg::DEFAULT_READ_PHASES,
    parameter bit         TABLE_ROM_MODE  = 1'b0,
    parameter string      MEM_DIR         = ".",
    parameter logic [3:0] CLK_CFG_ID      = 4'd0
) (
    input  logic        clk,
    input  logic        rst_n,
    // AXI4-Lite Slave interface (32-bit OCL BAR0)
    input  logic        s_axi_awvalid,
    input  logic [31:0] s_axi_awaddr,
    output logic        s_axi_awready,
    input  logic        s_axi_wvalid,
    input  logic [31:0] s_axi_wdata,
    input  logic [3:0]  s_axi_wstrb,
    output logic        s_axi_wready,
    output logic        s_axi_bvalid,
    output logic [1:0]  s_axi_bresp,
    input  logic        s_axi_bready,
    input  logic        s_axi_arvalid,
    input  logic [31:0] s_axi_araddr,
    output logic        s_axi_arready,
    output logic        s_axi_rvalid,
    output logic [31:0] s_axi_rdata,
    output logic [1:0]  s_axi_rresp,
    input  logic        s_axi_rready,
    // Virtual LED status output
    output logic [15:0] status_vled
);

  import csail2019_pkg::*;

  localparam int BASE_LIMBS      = MOD_BITS / LIMB_W;
  localparam int NUM_LIMBS       = BASE_LIMBS + 1;
  localparam int LIMB_BITS       = LIMB_W + REDUNDANT_BITS;
  localparam int WINDOW_LIMBS    = BASE_LIMBS / FOLD_FACTOR;
  localparam int REDUCE_LIMBS    = WINDOW_LIMBS + 3;
  localparam int NUM_CHUNKS      = num_chunks_for_limb(LIMB_BITS, TABLE_CHUNK_W);
  localparam int NUM_TABLES      = REDUCE_LIMBS * NUM_CHUNKS;
  localparam int TBL_SEL_W       = clog2_safe(NUM_TABLES);
  localparam int ADDR_W          = TABLE_CHUNK_W;
  localparam int WORDS_PER_ENTRY = (MOD_BITS + 31) / 32;
  localparam int WORD_IDX_W      = clog2_safe(WORDS_PER_ENTRY);
  localparam int LIMB_IDX_W      = clog2_safe(NUM_LIMBS);

  logic                         core_start;
  logic                         core_pause_req;
  logic                         core_resume;
  logic                         core_soft_reset;
  logic [63:0]                  core_target_iter;
  logic [63:0]                  core_chkpt_interval;
  logic                         core_state_wr_en;
  logic [LIMB_IDX_W-1:0]        core_state_wr_idx;
  logic [LIMB_BITS-1:0]         core_state_wr_data;
  logic [LIMB_IDX_W-1:0]        core_state_rd_idx;
  logic [LIMB_BITS-1:0]         core_state_rd_data;
  logic                         core_tbl_wr_en;
  logic [TBL_SEL_W-1:0]         core_tbl_wr_sel;
  logic [ADDR_W-1:0]            core_tbl_wr_addr;
  logic [WORD_IDX_W-1:0]        core_tbl_wr_word_idx;
  logic [31:0]                  core_tbl_wr_data;
  solver_state_e                core_state;
  logic [63:0]                  core_curr_iter;
  logic                         core_iter_done_pulse;
  logic                         tables_loaded;
  logic                         iter_hb_q;
  (* keep = "true", max_fanout = 128 *)
  logic                         rst_n_core_q;

  always_ff @(posedge clk) begin
    rst_n_core_q <= rst_n;
  end

  csail2019_ocl_regs #(
      .MOD_BITS        (MOD_BITS),
      .LIMB_W          (LIMB_W),
      .REDUNDANT_BITS  (REDUNDANT_BITS),
      .FOLD_FACTOR     (FOLD_FACTOR),
      .TABLE_CHUNK_W   (TABLE_CHUNK_W),
      .READ_PHASES     (READ_PHASES),
      .TABLE_ROM_MODE  (TABLE_ROM_MODE),
      .CLK_CFG_ID      (CLK_CFG_ID),
      .BASE_LIMBS      (BASE_LIMBS),
      .NUM_LIMBS       (NUM_LIMBS),
      .LIMB_BITS       (LIMB_BITS),
      .WINDOW_LIMBS    (WINDOW_LIMBS),
      .REDUCE_LIMBS    (REDUCE_LIMBS),
      .NUM_CHUNKS      (NUM_CHUNKS),
      .NUM_TABLES      (NUM_TABLES),
      .TBL_SEL_W       (TBL_SEL_W),
      .ADDR_W          (ADDR_W),
      .WORDS_PER_ENTRY (WORDS_PER_ENTRY),
      .WORD_IDX_W      (WORD_IDX_W),
      .LIMB_IDX_W      (LIMB_IDX_W)
  ) u_ocl_regs (
      .clk                  (clk),
      .rst_n                (rst_n),
      .s_axi_awvalid        (s_axi_awvalid),
      .s_axi_awaddr         (s_axi_awaddr),
      .s_axi_awready        (s_axi_awready),
      .s_axi_wvalid         (s_axi_wvalid),
      .s_axi_wdata          (s_axi_wdata),
      .s_axi_wstrb          (s_axi_wstrb),
      .s_axi_wready         (s_axi_wready),
      .s_axi_bvalid         (s_axi_bvalid),
      .s_axi_bresp          (s_axi_bresp),
      .s_axi_bready         (s_axi_bready),
      .s_axi_arvalid        (s_axi_arvalid),
      .s_axi_araddr         (s_axi_araddr),
      .s_axi_arready        (s_axi_arready),
      .s_axi_rvalid         (s_axi_rvalid),
      .s_axi_rdata          (s_axi_rdata),
      .s_axi_rresp          (s_axi_rresp),
      .s_axi_rready         (s_axi_rready),
      .core_start           (core_start),
      .core_pause_req       (core_pause_req),
      .core_resume          (core_resume),
      .core_soft_reset      (core_soft_reset),
      .core_target_iter     (core_target_iter),
      .core_chkpt_interval  (core_chkpt_interval),
      .core_state_wr_en     (core_state_wr_en),
      .core_state_wr_idx    (core_state_wr_idx),
      .core_state_wr_data   (core_state_wr_data),
      .core_state_rd_idx    (core_state_rd_idx),
      .core_state_rd_data   (core_state_rd_data),
      .core_tbl_wr_en       (core_tbl_wr_en),
      .core_tbl_wr_sel      (core_tbl_wr_sel),
      .core_tbl_wr_addr     (core_tbl_wr_addr),
      .core_tbl_wr_word_idx (core_tbl_wr_word_idx),
      .core_tbl_wr_data     (core_tbl_wr_data),
      .core_state           (core_state),
      .core_curr_iter       (core_curr_iter),
      .tables_loaded        (tables_loaded)
  );

  csail2019_solver_core #(
      .MOD_BITS        (MOD_BITS),
      .LIMB_W          (LIMB_W),
      .REDUNDANT_BITS  (REDUNDANT_BITS),
      .FOLD_FACTOR     (FOLD_FACTOR),
      .TABLE_CHUNK_W   (TABLE_CHUNK_W),
      .READ_PHASES     (READ_PHASES),
      .TABLE_ROM_MODE  (TABLE_ROM_MODE),
      .MEM_DIR         (MEM_DIR),
      .BASE_LIMBS      (BASE_LIMBS),
      .NUM_LIMBS       (NUM_LIMBS),
      .LIMB_BITS       (LIMB_BITS),
      .WINDOW_LIMBS    (WINDOW_LIMBS),
      .REDUCE_LIMBS    (REDUCE_LIMBS),
      .NUM_CHUNKS      (NUM_CHUNKS),
      .NUM_TABLES      (NUM_TABLES),
      .TBL_SEL_W       (TBL_SEL_W),
      .ADDR_W          (ADDR_W),
      .WORDS_PER_ENTRY (WORDS_PER_ENTRY),
      .WORD_IDX_W      (WORD_IDX_W),
      .LIMB_IDX_W      (LIMB_IDX_W)
  ) u_solver_core (
      .clk             (clk),
      .rst_n           (rst_n_core_q),
      .start           (core_start),
      .pause_req       (core_pause_req),
      .resume          (core_resume),
      .soft_reset      (core_soft_reset),
      .target_iter     (core_target_iter),
      .chkpt_interval  (core_chkpt_interval),
      .state_wr_en     (core_state_wr_en),
      .state_wr_idx    (core_state_wr_idx),
      .state_wr_data   (core_state_wr_data),
      .state_rd_idx    (core_state_rd_idx),
      .state_rd_data   (core_state_rd_data),
      .tbl_wr_en       (core_tbl_wr_en),
      .tbl_wr_sel      (core_tbl_wr_sel),
      .tbl_wr_addr     (core_tbl_wr_addr),
      .tbl_wr_word_idx (core_tbl_wr_word_idx),
      .tbl_wr_data     (core_tbl_wr_data),
      .state           (core_state),
      .curr_iter       (core_curr_iter),
      .iter_done_pulse (core_iter_done_pulse)
  );

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      iter_hb_q <= 1'b0;
    end else if (core_soft_reset || core_start) begin
      iter_hb_q <= 1'b0;
    end else if (core_iter_done_pulse) begin
      iter_hb_q <= ~iter_hb_q;
    end
  end

  assign status_vled = {
    core_curr_iter[7:0],
    2'b00,
    iter_hb_q,
    core_pause_req,
    TABLE_ROM_MODE,
    tables_loaded,
    core_state
  };

endmodule
