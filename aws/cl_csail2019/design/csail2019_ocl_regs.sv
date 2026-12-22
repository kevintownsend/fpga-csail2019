`timescale 1ns/1ps
// AXI4-Lite (OCL BAR0) control, status, table-loader, and limb checkpoint register bank.
// Decoupled from AWS cl_ports.vh so it compiles cleanly in standalone sim & OOC synthesis.
module csail2019_ocl_regs #(
    parameter int       MOD_BITS        = csail2019_pkg::DEFAULT_MOD_BITS,
    parameter int       LIMB_W          = csail2019_pkg::DEFAULT_LIMB_W,
    parameter int       REDUNDANT_BITS  = csail2019_pkg::DEFAULT_REDUNDANT_BITS,
    parameter int       FOLD_FACTOR     = csail2019_pkg::DEFAULT_FOLD_FACTOR,
    parameter int       TABLE_CHUNK_W   = csail2019_pkg::DEFAULT_TABLE_CHUNK_W,
    parameter int       READ_PHASES     = csail2019_pkg::DEFAULT_READ_PHASES,
    parameter bit       TABLE_ROM_MODE  = 1'b0,
    parameter logic [3:0] CLK_CFG_ID    = 4'd0,
    parameter int       BASE_LIMBS      = MOD_BITS / LIMB_W,
    parameter int       NUM_LIMBS       = BASE_LIMBS + 1,
    parameter int       LIMB_BITS       = LIMB_W + REDUNDANT_BITS,
    parameter int       WINDOW_LIMBS    = BASE_LIMBS / FOLD_FACTOR,
    parameter int       REDUCE_LIMBS    = WINDOW_LIMBS + 3,
    parameter int       NUM_CHUNKS      = csail2019_pkg::num_chunks_for_limb(LIMB_BITS, TABLE_CHUNK_W),
    parameter int       NUM_TABLES      = REDUCE_LIMBS * NUM_CHUNKS,
    parameter int       TBL_SEL_W       = csail2019_pkg::clog2_safe(NUM_TABLES),
    parameter int       ADDR_W          = TABLE_CHUNK_W,
    parameter int       WORDS_PER_ENTRY = (MOD_BITS + 31) / 32,
    parameter int       WORD_IDX_W      = csail2019_pkg::clog2_safe(WORDS_PER_ENTRY),
    parameter int       LIMB_IDX_W      = csail2019_pkg::clog2_safe(NUM_LIMBS)
) (
    input  logic                         clk,
    input  logic                         rst_n,
    // AXI4-Lite Slave interface (32-bit OCL BAR0)
    input  logic                         s_axi_awvalid,
    input  logic [31:0]                  s_axi_awaddr,
    output logic                         s_axi_awready,
    input  logic                         s_axi_wvalid,
    input  logic [31:0]                  s_axi_wdata,
    input  logic [3:0]                   s_axi_wstrb,
    output logic                         s_axi_wready,
    output logic                         s_axi_bvalid,
    output logic [1:0]                   s_axi_bresp,
    input  logic                         s_axi_bready,
    input  logic                         s_axi_arvalid,
    input  logic [31:0]                  s_axi_araddr,
    output logic                         s_axi_arready,
    output logic                         s_axi_rvalid,
    output logic [31:0]                  s_axi_rdata,
    output logic [1:0]                   s_axi_rresp,
    input  logic                         s_axi_rready,
    // Solver core control & configuration
    output logic                         core_start,
    output logic                         core_pause_req,
    output logic                         core_resume,
    output logic                         core_soft_reset,
    output logic [63:0]                  core_target_iter,
    output logic [63:0]                  core_chkpt_interval,
    // Solver core state limb bank interface
    output logic                         core_state_wr_en,
    output logic [LIMB_IDX_W-1:0]        core_state_wr_idx,
    output logic [LIMB_BITS-1:0]         core_state_wr_data,
    output logic [LIMB_IDX_W-1:0]        core_state_rd_idx,
    input  logic [LIMB_BITS-1:0]         core_state_rd_data,
    // Solver core runtime reduction table write interface
    output logic                         core_tbl_wr_en,
    output logic [TBL_SEL_W-1:0]         core_tbl_wr_sel,
    output logic [ADDR_W-1:0]            core_tbl_wr_addr,
    output logic [WORD_IDX_W-1:0]        core_tbl_wr_word_idx,
    output logic [31:0]                  core_tbl_wr_data,
    // Solver core status
    input  csail2019_pkg::solver_state_e core_state,
    input  logic [63:0]                  core_curr_iter,
    output logic                         tables_loaded
);

  import csail2019_pkg::*;

  localparam int CYC_PER_ITER = (FOLD_FACTOR * (READ_PHASES + 7)) + 8;

  localparam logic [9:0] REG_CTRL           = 10'h000; // 0x0000
  localparam logic [9:0] REG_STATUS         = 10'h001; // 0x0004
  localparam logic [9:0] REG_BUILD_ID       = 10'h002; // 0x0008
  localparam logic [9:0] REG_CLK_CFG        = 10'h003; // 0x000C
  localparam logic [9:0] REG_TARGET_ITER_LO = 10'h004; // 0x0010
  localparam logic [9:0] REG_TARGET_ITER_HI = 10'h005; // 0x0014
  localparam logic [9:0] REG_CURR_ITER_LO   = 10'h006; // 0x0018
  localparam logic [9:0] REG_CURR_ITER_HI   = 10'h007; // 0x001C
  localparam logic [9:0] REG_CHKPT_INT_LO   = 10'h008; // 0x0020
  localparam logic [9:0] REG_CHKPT_INT_HI   = 10'h009; // 0x0024
  localparam logic [9:0] REG_TABLE_SEL      = 10'h00A; // 0x0028
  localparam logic [9:0] REG_TABLE_ADDR     = 10'h00B; // 0x002C
  localparam logic [9:0] REG_TABLE_WORD_IDX = 10'h00C; // 0x0030
  localparam logic [9:0] REG_TABLE_WDATA    = 10'h00D; // 0x0034
  localparam logic [9:0] REG_TABLE_CMD      = 10'h00E; // 0x0038

  function automatic logic [31:0] apply_wstrb(
      input logic [31:0] old_val,
      input logic [31:0] new_val,
      input logic [3:0]  strb
  );
    logic [31:0] res;
    begin
      res = old_val;
      for (int b = 0; b < 4; b = b + 1) begin
        if (strb[b]) begin
          res[(b*8)+:8] = new_val[(b*8)+:8];
        end
      end
      return res;
    end
  endfunction

  // AXI4-Lite write channel state (registered-ready + 1-cycle execute stage)
  logic        aw_cap_q;
  logic        w_cap_q;
  logic        wr_exec_q;
  logic        bvalid_q;
  logic [9:0]  wr_addr_q;
  logic [31:0] wr_data_q;
  logic [3:0]  wr_strb_q;

  // AXI4-Lite read channel state (registered-ready + 2-cycle execute stage for pipelined state readback)
  logic        rd_exec_q;
  logic        rd_exec_d_q;
  logic        rvalid_q;
  logic [9:0]  rd_addr_q;
  logic [31:0] rdata_q;

  // Register file storage
  logic                  core_start_q;
  logic                  core_resume_q;
  logic                  core_soft_reset_q;
  logic                  pause_req_q;
  logic                  tables_loaded_q;
  logic                  auto_inc_en_q;
  logic [63:0]           target_iter_q;
  logic [63:0]           chkpt_int_q;
  logic [31:0]           curr_iter_hi_shadow_q;
  logic                  curr_iter_shadow_valid_q;
  logic [TBL_SEL_W-1:0]  tbl_sel_q;
  logic [ADDR_W-1:0]     tbl_addr_q;
  logic [WORD_IDX_W-1:0] tbl_word_idx_q;
  logic [31:0]           tbl_wdata_q;

  // Registered core write-strobe outputs (breaks u_ocl_regs -> cross-SLR write paths)
  logic                  core_state_wr_en_q;
  logic [LIMB_IDX_W-1:0] core_state_wr_idx_q;
  logic [LIMB_BITS-1:0]  core_state_wr_data_q;
  logic                  core_tbl_wr_en_q;
  logic [TBL_SEL_W-1:0]  core_tbl_wr_sel_q;
  logic [ADDR_W-1:0]     core_tbl_wr_addr_q;
  logic [WORD_IDX_W-1:0] core_tbl_wr_word_idx_q;
  logic [31:0]           core_tbl_wr_data_q;
  logic                  core_state_wr_en_next;
  logic                  core_tbl_wr_en_next;
  logic [31:0]           core_tbl_wr_data_next;

  logic aw_hs;
  logic w_hs;
  logic ar_hs;
  logic tables_loaded_eff;
  logic can_start;
  logic [31:0] build_id_val;
  logic [31:0] clk_cfg_val;
  logic [31:0] rd_mux_data;
  logic [31:0] tbl_wdata_next;

  logic _unused_axi_addr_bits;
  assign _unused_axi_addr_bits = &{
    1'b0,
    s_axi_awaddr[31:12],
    s_axi_awaddr[1:0],
    s_axi_araddr[31:12],
    s_axi_araddr[1:0]
  };

  assign build_id_val = {
    8'hC5,
    4'h1,
    4'(FOLD_FACTOR),
    8'(NUM_LIMBS),
    4'(READ_PHASES),
    4'(TABLE_CHUNK_W)
  };

  assign clk_cfg_val = {
    12'(MOD_BITS),
    8'(CYC_PER_ITER),
    5'(LIMB_W),
    3'(REDUNDANT_BITS),
    CLK_CFG_ID
  };

  assign tables_loaded_eff = TABLE_ROM_MODE ? 1'b1 : tables_loaded_q;
  assign tables_loaded     = tables_loaded_eff;
  assign can_start         = tables_loaded_eff &&
                             ((core_state == STATE_IDLE) || (core_state == STATE_DONE));

  // Handshakes with strictly registered ready/valid signaling
  assign s_axi_awready = !aw_cap_q && !wr_exec_q && !bvalid_q;
  assign s_axi_wready  = !w_cap_q  && !wr_exec_q && !bvalid_q;
  assign s_axi_bvalid  = bvalid_q;
  assign s_axi_bresp   = 2'b00;

  assign s_axi_arready = !rd_exec_q && !rd_exec_d_q && !rvalid_q;
  assign s_axi_rvalid  = rvalid_q;
  assign s_axi_rdata   = rdata_q;
  assign s_axi_rresp   = 2'b00;

  assign aw_hs = s_axi_awvalid && s_axi_awready;
  assign w_hs  = s_axi_wvalid  && s_axi_wready;
  assign ar_hs = s_axi_arvalid && s_axi_arready;

  assign core_start          = core_start_q;
  assign core_resume         = core_resume_q;
  assign core_soft_reset     = core_soft_reset_q;
  assign core_pause_req      = pause_req_q;
  assign core_target_iter    = target_iter_q;
  assign core_chkpt_interval = chkpt_int_q;

  assign tbl_wdata_next = apply_wstrb(tbl_wdata_q, wr_data_q, wr_strb_q);

  // Drive state read index directly from captured rd_addr_q for clean registered readback
  assign core_state_rd_idx = (rd_addr_q[7:0] < 8'(NUM_LIMBS)) ? rd_addr_q[LIMB_IDX_W-1:0] : '0;

  // Drive core write outputs from registered *_q stage.
  assign core_state_wr_en     = core_state_wr_en_q;
  assign core_state_wr_idx    = core_state_wr_idx_q;
  assign core_state_wr_data   = core_state_wr_data_q;
  assign core_tbl_wr_en       = core_tbl_wr_en_q;
  assign core_tbl_wr_sel      = core_tbl_wr_sel_q;
  assign core_tbl_wr_addr     = core_tbl_wr_addr_q;
  assign core_tbl_wr_word_idx = core_tbl_wr_word_idx_q;
  assign core_tbl_wr_data     = core_tbl_wr_data_q;

  // Combinational core write-strobe decode from registered wr_exec_q stage.
  // Core control pulses (start/resume/soft_reset) and write buses are registered separately.
  always_comb begin
    core_state_wr_en_next = 1'b0;
    core_tbl_wr_en_next   = 1'b0;
    core_tbl_wr_data_next = tbl_wdata_q;

    if (wr_exec_q) begin
      if (wr_addr_q == REG_TABLE_WDATA) begin
        if (!TABLE_ROM_MODE && (core_state == STATE_IDLE) && auto_inc_en_q && (|wr_strb_q)) begin
          core_tbl_wr_en_next   = 1'b1;
          core_tbl_wr_data_next = tbl_wdata_next;
        end
      end else if (wr_addr_q == REG_TABLE_CMD) begin
        if (!TABLE_ROM_MODE && (core_state == STATE_IDLE) && wr_strb_q[0] && wr_data_q[0]) begin
          core_tbl_wr_en_next   = 1'b1;
          core_tbl_wr_data_next = tbl_wdata_q;
        end
      end else if (wr_addr_q[9:8] == 2'b01) begin
        if ((core_state == STATE_IDLE) && (wr_addr_q[7:0] < 8'(NUM_LIMBS)) && (|wr_strb_q)) begin
          core_state_wr_en_next = 1'b1;
        end
      end
    end
  end

  // Combinational read data mux from registered rd_addr_q
  always_comb begin
    rd_mux_data = 32'd0;
    if (rd_addr_q[9:8] == 2'b01) begin
      if (rd_addr_q[7:0] < 8'(NUM_LIMBS)) begin
        rd_mux_data = 32'(core_state_rd_data);
      end
    end else begin
      case (rd_addr_q)
        REG_CTRL:           rd_mux_data = {30'd0, pause_req_q, 1'b0};
        REG_STATUS:         rd_mux_data = {27'd0, pause_req_q, TABLE_ROM_MODE, tables_loaded_eff, core_state};
        REG_BUILD_ID:       rd_mux_data = build_id_val;
        REG_CLK_CFG:        rd_mux_data = clk_cfg_val;
        REG_TARGET_ITER_LO: rd_mux_data = target_iter_q[31:0];
        REG_TARGET_ITER_HI: rd_mux_data = target_iter_q[63:32];
        REG_CURR_ITER_LO:   rd_mux_data = core_curr_iter[31:0];
        REG_CURR_ITER_HI:   rd_mux_data = curr_iter_shadow_valid_q ? curr_iter_hi_shadow_q : core_curr_iter[63:32];
        REG_CHKPT_INT_LO:   rd_mux_data = chkpt_int_q[31:0];
        REG_CHKPT_INT_HI:   rd_mux_data = chkpt_int_q[63:32];
        REG_TABLE_SEL:      rd_mux_data = 32'(tbl_sel_q);
        REG_TABLE_ADDR:     rd_mux_data = 32'(tbl_addr_q);
        REG_TABLE_WORD_IDX: rd_mux_data = 32'(tbl_word_idx_q);
        REG_TABLE_WDATA:    rd_mux_data = tbl_wdata_q;
        REG_TABLE_CMD:      rd_mux_data = {29'd0, auto_inc_en_q, 2'b00};
        default:            rd_mux_data = 32'd0;
      endcase
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      aw_cap_q                 <= 1'b0;
      w_cap_q                  <= 1'b0;
      wr_exec_q                <= 1'b0;
      bvalid_q                 <= 1'b0;
      wr_addr_q                <= 10'd0;
      wr_data_q                <= 32'd0;
      wr_strb_q                <= 4'd0;
      rd_exec_q                <= 1'b0;
      rd_exec_d_q              <= 1'b0;
      rvalid_q                 <= 1'b0;
      rd_addr_q                <= 10'd0;
      rdata_q                  <= 32'd0;
      core_start_q             <= 1'b0;
      core_resume_q            <= 1'b0;
      core_soft_reset_q        <= 1'b0;
      pause_req_q              <= 1'b0;
      tables_loaded_q          <= TABLE_ROM_MODE;
      auto_inc_en_q            <= 1'b0;
      target_iter_q            <= 64'd0;
      chkpt_int_q              <= 64'd0;
      curr_iter_hi_shadow_q    <= 32'd0;
      curr_iter_shadow_valid_q <= 1'b0;
      tbl_sel_q                <= '0;
      tbl_addr_q               <= '0;
      tbl_word_idx_q           <= '0;
      tbl_wdata_q              <= 32'd0;
      core_state_wr_en_q       <= 1'b0;
      core_state_wr_idx_q      <= '0;
      core_state_wr_data_q     <= '0;
      core_tbl_wr_en_q         <= 1'b0;
      core_tbl_wr_sel_q        <= '0;
      core_tbl_wr_addr_q       <= '0;
      core_tbl_wr_word_idx_q   <= '0;
      core_tbl_wr_data_q       <= 32'd0;
    end else begin
      core_start_q           <= 1'b0;
      core_resume_q          <= 1'b0;
      core_soft_reset_q      <= 1'b0;
      core_state_wr_en_q     <= core_state_wr_en_next;
      core_state_wr_idx_q    <= wr_addr_q[LIMB_IDX_W-1:0];
      core_state_wr_data_q   <= wr_data_q[LIMB_BITS-1:0];
      core_tbl_wr_en_q       <= core_tbl_wr_en_next;
      core_tbl_wr_sel_q      <= tbl_sel_q;
      core_tbl_wr_addr_q     <= tbl_addr_q;
      core_tbl_wr_word_idx_q <= tbl_word_idx_q;
      core_tbl_wr_data_q     <= core_tbl_wr_data_next;
      // Write AXI-Lite capture -> execute -> bvalid FSM
      if (aw_hs) begin
        wr_addr_q <= s_axi_awaddr[11:2];
      end
      if (w_hs) begin
        wr_data_q <= s_axi_wdata;
        wr_strb_q <= s_axi_wstrb;
      end

      if (wr_exec_q) begin
        wr_exec_q <= 1'b0;
        bvalid_q  <= 1'b1;
      end else if (bvalid_q) begin
        if (s_axi_bready) begin
          bvalid_q <= 1'b0;
        end
      end else if ((aw_cap_q || aw_hs) && (w_cap_q || w_hs)) begin
        wr_exec_q <= 1'b1;
        aw_cap_q  <= 1'b0;
        w_cap_q   <= 1'b0;
      end else begin
        if (aw_hs) begin
          aw_cap_q <= 1'b1;
        end
        if (w_hs) begin
          w_cap_q <= 1'b1;
        end
      end

      // Read AXI-Lite capture -> execute (core state_rd_data pipeline) -> rvalid FSM
      if (ar_hs) begin
        rd_addr_q <= s_axi_araddr[11:2];
        rd_exec_q <= 1'b1;
      end else if (rd_exec_q) begin
        rd_exec_q   <= 1'b0;
        rd_exec_d_q <= 1'b1;
      end else if (rd_exec_d_q) begin
        rd_exec_d_q <= 1'b0;
        rvalid_q    <= 1'b1;
        rdata_q     <= rd_mux_data;
        if (rd_addr_q == REG_CURR_ITER_LO) begin
          curr_iter_hi_shadow_q    <= core_curr_iter[63:32];
          curr_iter_shadow_valid_q <= 1'b1;
        end else if (rd_addr_q == REG_CURR_ITER_HI) begin
          curr_iter_shadow_valid_q <= 1'b0;
        end
      end else if (rvalid_q && s_axi_rready) begin
        rvalid_q <= 1'b0;
      end

      // Register write execution
      if (wr_exec_q) begin
        case (wr_addr_q)
          REG_CTRL: begin
            if (wr_strb_q[0]) begin
              if (wr_data_q[3]) begin
                core_soft_reset_q        <= 1'b1;
                pause_req_q              <= 1'b0;
                curr_iter_shadow_valid_q <= 1'b0;
              end else if (wr_data_q[0] && can_start) begin
                core_start_q             <= 1'b1;
                pause_req_q              <= 1'b0;
                curr_iter_shadow_valid_q <= 1'b0;
              end else if (wr_data_q[2] && (core_state == STATE_PAUSED)) begin
                core_resume_q <= 1'b1;
                pause_req_q   <= 1'b0;
              end else begin
                pause_req_q <= wr_data_q[1];
              end
            end
          end

          REG_TARGET_ITER_LO: begin
            if ((core_state == STATE_IDLE) || (core_state == STATE_DONE)) begin
              target_iter_q[31:0] <= apply_wstrb(target_iter_q[31:0], wr_data_q, wr_strb_q);
            end
          end

          REG_TARGET_ITER_HI: begin
            if ((core_state == STATE_IDLE) || (core_state == STATE_DONE)) begin
              target_iter_q[63:32] <= apply_wstrb(target_iter_q[63:32], wr_data_q, wr_strb_q);
            end
          end

          REG_CHKPT_INT_LO: begin
            if (core_state != STATE_RUN) begin
              chkpt_int_q[31:0] <= apply_wstrb(chkpt_int_q[31:0], wr_data_q, wr_strb_q);
            end
          end

          REG_CHKPT_INT_HI: begin
            if (core_state != STATE_RUN) begin
              chkpt_int_q[63:32] <= apply_wstrb(chkpt_int_q[63:32], wr_data_q, wr_strb_q);
            end
          end

          REG_TABLE_SEL: begin
            if (!TABLE_ROM_MODE && (core_state == STATE_IDLE)) begin
              for (int bit_i = 0; bit_i < TBL_SEL_W; bit_i = bit_i + 1) begin
                if (wr_strb_q[bit_i / 8]) begin
                  tbl_sel_q[bit_i] <= wr_data_q[bit_i];
                end
              end
            end
          end

          REG_TABLE_ADDR: begin
            if (!TABLE_ROM_MODE && (core_state == STATE_IDLE)) begin
              for (int bit_i = 0; bit_i < ADDR_W; bit_i = bit_i + 1) begin
                if (wr_strb_q[bit_i / 8]) begin
                  tbl_addr_q[bit_i] <= wr_data_q[bit_i];
                end
              end
            end
          end

          REG_TABLE_WORD_IDX: begin
            if (!TABLE_ROM_MODE && (core_state == STATE_IDLE)) begin
              for (int bit_i = 0; bit_i < WORD_IDX_W; bit_i = bit_i + 1) begin
                if (wr_strb_q[bit_i / 8]) begin
                  tbl_word_idx_q[bit_i] <= wr_data_q[bit_i];
                end
              end
            end
          end

          REG_TABLE_WDATA: begin
            if (!TABLE_ROM_MODE && (core_state == STATE_IDLE)) begin
              tbl_wdata_q <= tbl_wdata_next;
              if (auto_inc_en_q && (|wr_strb_q)) begin
                tables_loaded_q <= 1'b0;
                if (tbl_word_idx_q == WORD_IDX_W'(WORDS_PER_ENTRY - 1)) begin
                  tbl_word_idx_q <= '0;
                  tbl_addr_q     <= tbl_addr_q + ADDR_W'(1);
                end else begin
                  tbl_word_idx_q <= tbl_word_idx_q + WORD_IDX_W'(1);
                end
              end
            end
          end

          REG_TABLE_CMD: begin
            if (!TABLE_ROM_MODE && wr_strb_q[0]) begin
              auto_inc_en_q <= wr_data_q[2];
              if (wr_data_q[1]) begin
                tables_loaded_q <= 1'b1;
              end else if ((core_state == STATE_IDLE) && wr_data_q[0]) begin
                tables_loaded_q <= 1'b0;
              end
            end
          end

          default: begin
          end
        endcase
      end
    end
  end

endmodule
