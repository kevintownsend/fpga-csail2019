`timescale 1ns/1ps
// Top-level portable CSAIL 2019 multi-cycle modular squaring solver core.
// Executes one modular squaring every FOLD_FACTOR * (READ_PHASES + 7) + 9 clock cycles.
module csail2019_solver_core #(
    parameter int    MOD_BITS        = csail2019_pkg::DEFAULT_MOD_BITS,
    parameter int    LIMB_W          = csail2019_pkg::DEFAULT_LIMB_W,
    parameter int    REDUNDANT_BITS  = csail2019_pkg::DEFAULT_REDUNDANT_BITS,
    parameter int    FOLD_FACTOR     = csail2019_pkg::DEFAULT_FOLD_FACTOR,
    parameter int    TABLE_CHUNK_W   = csail2019_pkg::DEFAULT_TABLE_CHUNK_W,
    parameter int    READ_PHASES     = csail2019_pkg::DEFAULT_READ_PHASES,
    parameter bit    TABLE_ROM_MODE  = 1'b0,
    parameter string MEM_DIR         = ".",
    parameter int    BASE_LIMBS      = MOD_BITS / LIMB_W,
    parameter int    NUM_LIMBS       = BASE_LIMBS + 1,
    parameter int    LIMB_BITS       = LIMB_W + REDUNDANT_BITS,
    parameter int    WINDOW_LIMBS    = BASE_LIMBS / FOLD_FACTOR,
    parameter int    REDUCE_LIMBS    = WINDOW_LIMBS + 3,
    parameter int    NUM_CHUNKS      = csail2019_pkg::num_chunks_for_limb(LIMB_BITS, TABLE_CHUNK_W),
    parameter int    NUM_TABLES      = REDUCE_LIMBS * NUM_CHUNKS,
    parameter int    TBL_SEL_W       = csail2019_pkg::clog2_safe(NUM_TABLES),
    parameter int    ADDR_W          = TABLE_CHUNK_W,
    parameter int    WORDS_PER_ENTRY = (MOD_BITS + 31) / 32,
    parameter int    WORD_IDX_W      = csail2019_pkg::clog2_safe(WORDS_PER_ENTRY),
    parameter int    LIMB_IDX_W      = csail2019_pkg::clog2_safe(NUM_LIMBS)
) (
    input  logic                         clk,
    input  logic                         rst_n,
    // Control pulses & configuration
    input  logic                         start,
    input  logic                         pause_req,
    input  logic                         resume,
    input  logic                         soft_reset,
    input  logic [63:0]                  target_iter,
    input  logic [63:0]                  chkpt_interval,
    // State limb register bank access (RW in IDLE, RO in PAUSED/DONE; 1-cycle registered readback)
    input  logic                         state_wr_en,
    input  logic [LIMB_IDX_W-1:0]        state_wr_idx,
    input  logic [LIMB_BITS-1:0]         state_wr_data,
    input  logic [LIMB_IDX_W-1:0]        state_rd_idx,
    output logic [LIMB_BITS-1:0]         state_rd_data,
    // Runtime reduction table loader (used when TABLE_ROM_MODE == 0)
    input  logic                         tbl_wr_en,
    input  logic [TBL_SEL_W-1:0]         tbl_wr_sel,
    input  logic [ADDR_W-1:0]            tbl_wr_addr,
    input  logic [WORD_IDX_W-1:0]        tbl_wr_word_idx,
    input  logic [31:0]                  tbl_wr_data,
    // Status outputs
    output csail2019_pkg::solver_state_e state,
    output logic [63:0]                  curr_iter,
    output logic                         iter_done_pulse
);

  import csail2019_pkg::*;

  typedef enum logic [3:0] {
    PH_STATE_DIST   = 4'd0,
    PH_S0_0         = 4'd1,
    PH_S0_1         = 4'd2,
    PH_S0_2         = 4'd3,
    PH_S0_3         = 4'd4,
    PH_S0_4         = 4'd5,
    PH_S0_5         = 4'd6,
    PH_HORNER       = 4'd7,
    PH_STATE_NORM   = 4'd8,
    PH_STATE_SETTLE = 4'd9
  } iter_phase_e;

  localparam int S_LIMB_W     = LIMB_W + 2;
  localparam int SLICE_W      = clog2_safe(FOLD_FACTOR);
  localparam int PHASE_W      = clog2_safe(READ_PHASES);
  localparam int SUB_W        = clog2_safe(READ_PHASES + 7);
  localparam int D0_W         = clog2_safe(BASE_LIMBS);
  localparam int LO_IDX_W     = clog2_safe(WINDOW_LIMBS + 2);
  localparam int COL_SLR0_END = (BASE_LIMBS == 192) ? 63  : ((BASE_LIMBS >= 3) ? ((BASE_LIMBS + 2) / 3) : 1);
  localparam int COL_SLR1_END = (BASE_LIMBS == 192) ? 126 : ((BASE_LIMBS >= 3) ? (((2 * BASE_LIMBS) + 1) / 3) : BASE_LIMBS);
  localparam int RD_GRP_SZ    = 16;
  localparam int RD_NUM_GRP   = (NUM_LIMBS + RD_GRP_SZ - 1) / RD_GRP_SZ;
  localparam int RD_GRP_W     = clog2_safe(RD_NUM_GRP);

  // Per-SLR local reset hubs (3 FFs driven from rst_n; prevents cross-SLR reset replication).
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic rst_n_slr0_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic rst_n_slr1_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic rst_n_slr2_q;

  always_ff @(posedge clk) begin
    rst_n_slr0_q <= rst_n;
    rst_n_slr1_q <= rst_n;
    rst_n_slr2_q <= rst_n;
  end

  solver_state_e                          fsm_state_q;
  iter_phase_e                            iter_phase_q;
  logic [SLICE_W-1:0]                     m_q;
  logic [SUB_W-1:0]                       sub_q;
  logic [63:0]                            curr_iter_q;
  logic [63:0]                            chkpt_rem_q;
  logic                                   iter_done_q;

  // SLR1-hub state_mid_q + 1 resetless bank per SLR (keep/shreg_extract=no blocks DSP A1/B1 absorption).
  // The 3 banks are identical free-running copies, so dont_touch stops opt_design from merging them across SLRs.
  (* equivalent_register_removal = "no", shreg_extract = "no", keep = "true" *) logic [NUM_LIMBS-1:0][LIMB_BITS-1:0] state_mid_q;
  (* equivalent_register_removal = "no", shreg_extract = "no", dont_touch = "true" *) logic [NUM_LIMBS-1:0][LIMB_BITS-1:0] state_slr0_q;
  (* equivalent_register_removal = "no", shreg_extract = "no", dont_touch = "true" *) logic [NUM_LIMBS-1:0][LIMB_BITS-1:0] state_slr1_q;
  (* equivalent_register_removal = "no", shreg_extract = "no", dont_touch = "true" *) logic [NUM_LIMBS-1:0][LIMB_BITS-1:0] state_slr2_q;

  // 2-stage registered 16-to-1 -> RD_NUM_GRP-to-1 readback mux (anchored in SLR1).
  logic [RD_NUM_GRP-1:0][LIMB_BITS-1:0]   state_rd_grp_q;
  logic [RD_GRP_W-1:0]                    state_rd_grp_sel_q;
  logic                                   state_rd_oob_q;

  logic [BASE_LIMBS-1:0][S_LIMB_W-1:0]    x_lo_q;
  logic [BASE_LIMBS-1:0][S_LIMB_W-1:0]    x_lo_next;
  logic [1:0][S_LIMB_W-1:0]               lo_spill_q;

  // Per-SLR distributed lo_limbs & d0 copies (zero SLR crossing into x_lo_q).
  (* equivalent_register_removal = "no" *) logic [WINDOW_LIMBS+1:0][S_LIMB_W-1:0] lo_limbs_slr0_q;
  (* equivalent_register_removal = "no" *) logic [WINDOW_LIMBS+1:0][S_LIMB_W-1:0] lo_limbs_slr1_d_q;
  (* equivalent_register_removal = "no" *) logic [WINDOW_LIMBS+1:0][S_LIMB_W-1:0] lo_limbs_slr2_q;
  (* equivalent_register_removal = "no" *) logic [D0_W-1:0]                       d0_slr0_q;
  (* equivalent_register_removal = "no" *) logic [D0_W-1:0]                       d0_slr1_q;
  (* equivalent_register_removal = "no" *) logic [D0_W-1:0]                       d0_slr2_q;

  (* equivalent_register_removal = "no", max_fanout = 64 *) logic x_lo_dist_slr0_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic x_lo_dist_slr1_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic x_lo_dist_slr2_q;
  (* equivalent_register_removal = "no" *) logic [3:0]  x_lo_acc_en_slr0_q;
  (* equivalent_register_removal = "no" *) logic [3:0]  x_lo_acc_en_slr1_q;
  (* equivalent_register_removal = "no" *) logic [3:0]  x_lo_acc_en_slr2_q;
  (* equivalent_register_removal = "no" *) logic [3:0]  x_lo_clr_slr0_q;
  (* equivalent_register_removal = "no" *) logic [3:0]  x_lo_clr_slr1_q;
  (* equivalent_register_removal = "no" *) logic [3:0]  x_lo_clr_slr2_q;
  (* equivalent_register_removal = "no" *) logic [31:0] state_load_slr1_q;

  logic                                       state_wr_en_slr1_q;
  logic [LIMB_IDX_W-1:0]                      state_wr_idx_slr1_q;
  (* max_fanout = 32 *) logic [LIMB_BITS-1:0] state_wr_data_slr1_q;

  logic                                   sq_slice_m_load;
  logic [SLICE_W-1:0]                     sq_slice_m_next;
  logic [D0_W-1:0]                        sq_d0_slr1_q;
  logic [REDUCE_LIMBS-1:0][S_LIMB_W-1:0]  sq_hi_slr1_q;
  logic [WINDOW_LIMBS+1:0][S_LIMB_W-1:0]  sq_lo_slr1_q;

  logic                                   red_vp_prep_pre;
  logic                                   red_rd_en_pre;
  logic [PHASE_W-1:0]                     red_rd_phase_pre;
  logic                                   red_is_last_pre;
  logic                                   red_clr_pre;
  logic                                   red_is_last;
  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]    red_acc_q;
  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]    red_next_acc;

  assign state           = fsm_state_q;
  assign curr_iter       = curr_iter_q;
  assign iter_done_pulse = iter_done_q;
  assign state_rd_data   = state_rd_oob_q ? '0 : state_rd_grp_q[state_rd_grp_sel_q];

  logic _unused_next_acc;
  assign _unused_next_acc = &{1'b0, red_next_acc[0][0]};

  squarer_slice #(
      .BASE_LIMBS     (BASE_LIMBS),
      .LIMB_W         (LIMB_W),
      .REDUNDANT_BITS (REDUNDANT_BITS),
      .FOLD_FACTOR    (FOLD_FACTOR),
      .NUM_LIMBS      (NUM_LIMBS),
      .LIMB_BITS      (LIMB_BITS),
      .WINDOW_LIMBS   (WINDOW_LIMBS),
      .REDUCE_LIMBS   (REDUCE_LIMBS),
      .S_LIMB_W       (S_LIMB_W),
      .SLICE_W        (SLICE_W),
      .D0_W           (D0_W)
  ) u_squarer (
      .clk             (clk),
      .rst_n_slr0      (rst_n_slr0_q),
      .rst_n_slr1      (rst_n_slr1_q),
      .rst_n_slr2      (rst_n_slr2_q),
      .slice_m_load    (sq_slice_m_load),
      .slice_m_next    (sq_slice_m_next),
      .limbs_in_slr0   (state_slr0_q),
      .limbs_in_slr1   (state_slr1_q),
      .limbs_in_slr2   (state_slr2_q),
      .d0_slr1_q       (sq_d0_slr1_q),
      .hi_limbs_slr1_q (sq_hi_slr1_q),
      .lo_limbs_slr1_q (sq_lo_slr1_q)
  );

  horner_reducer #(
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
      .S_LIMB_W        (S_LIMB_W),
      .NUM_CHUNKS      (NUM_CHUNKS),
      .NUM_TABLES      (NUM_TABLES),
      .TBL_SEL_W       (TBL_SEL_W),
      .ADDR_W          (ADDR_W),
      .WORDS_PER_ENTRY (WORDS_PER_ENTRY),
      .WORD_IDX_W      (WORD_IDX_W)
  ) u_reducer (
      .clk             (clk),
      .rst_n_slr0      (rst_n_slr0_q),
      .rst_n_slr1      (rst_n_slr1_q),
      .rst_n_slr2      (rst_n_slr2_q),
      .vp_prep_pre     (red_vp_prep_pre),
      .rd_en_pre       (red_rd_en_pre),
      .rd_phase_pre    (red_rd_phase_pre),
      .is_last_pre     (red_is_last_pre),
      .clr_pre         (red_clr_pre),
      .hi_limbs        (sq_hi_slr1_q),
      .lo_spill        (lo_spill_q),
      .x_lo            (x_lo_q),
      .tbl_wr_en       (tbl_wr_en && (fsm_state_q == STATE_IDLE)),
      .tbl_wr_sel      (tbl_wr_sel),
      .tbl_wr_addr     (tbl_wr_addr),
      .tbl_wr_word_idx (tbl_wr_word_idx),
      .tbl_wr_data     (tbl_wr_data),
      .acc_q           (red_acc_q),
      .next_acc_comb   (red_next_acc)
  );

  // Schedule decoder for the (FOLD_FACTOR * (READ_PHASES + 7) + 9)-cycle loop.
  // The squarer needs its slice select and operands stable for 2 cycles (see cl_timing_user.xdc):
  //   - each slice is loaded with vp_prep_pre, READ_PHASES + 1 cycles before its operands are used;
  //   - PH_STATE_SETTLE gives the first slice a second cycle after state_slr*_q changes.
  always_comb begin
    sq_slice_m_load  = 1'b0;
    sq_slice_m_next  = '0;
    red_vp_prep_pre  = 1'b0;
    red_rd_en_pre    = 1'b0;
    red_rd_phase_pre = '0;
    red_is_last_pre  = 1'b0;
    red_clr_pre      = 1'b0;
    red_is_last      = 1'b0;

    if (fsm_state_q != STATE_RUN) begin
      red_clr_pre     = 1'b1;
      sq_slice_m_load = 1'b1;
      sq_slice_m_next = '0;
    end else begin
      case (iter_phase_q)
        PH_STATE_DIST: begin
          red_clr_pre     = 1'b1;
          sq_slice_m_load = 1'b1;
          sq_slice_m_next = '0;
        end

        PH_STATE_SETTLE: begin
        end

        PH_S0_0: begin
        end

        PH_S0_1: begin
        end

        PH_S0_2: begin
        end

        PH_S0_3: begin
        end

        PH_S0_4: begin
        end

        PH_S0_5: begin
          red_vp_prep_pre = 1'b1;
          red_is_last_pre = (FOLD_FACTOR == 1);
          sq_slice_m_load = 1'b1;
          sq_slice_m_next = red_is_last_pre ? '0 : SLICE_W'(1);
        end

        PH_HORNER: begin
          red_is_last = (m_q == SLICE_W'(FOLD_FACTOR - 1));

          if (sub_q == SUB_W'(1)) begin
            red_rd_en_pre    = 1'b1;
            red_rd_phase_pre = '0;
          end else if ((sub_q >= SUB_W'(2)) && (sub_q < SUB_W'(READ_PHASES + 1))) begin
            red_rd_en_pre    = 1'b1;
            red_rd_phase_pre = PHASE_W'(sub_q - SUB_W'(1));
          end

          if (sub_q == SUB_W'(READ_PHASES + 6)) begin
            if (!red_is_last) begin
              red_vp_prep_pre = 1'b1;
              red_is_last_pre = ((m_q + SLICE_W'(1)) == SLICE_W'(FOLD_FACTOR - 1));
              sq_slice_m_load = 1'b1;
              sq_slice_m_next = red_is_last_pre ? '0 : (m_q + SLICE_W'(2));
            end
          end
        end

        PH_STATE_NORM: begin
          red_clr_pre     = 1'b0;
          sq_slice_m_load = 1'b1;
          sq_slice_m_next = '0;
        end

        default: begin
        end
      endcase
    end
  end

  // Local per-SLR accumulation of lo_limbs_slr*_q at window offset d0_slr*_q (zero SLR crossing).
  always_comb begin
    int offset_j;

    x_lo_next = x_lo_q;
    for (int j = 0; j < BASE_LIMBS; j = j + 1) begin
      if (j < COL_SLR0_END) begin
        offset_j = j - int'(d0_slr0_q);
        if ((offset_j >= 0) && (offset_j < (WINDOW_LIMBS + 2))) begin
          x_lo_next[j] = x_lo_q[j] + lo_limbs_slr0_q[offset_j[LO_IDX_W-1:0]];
        end
      end else if (j < COL_SLR1_END) begin
        offset_j = j - int'(d0_slr1_q);
        if ((offset_j >= 0) && (offset_j < (WINDOW_LIMBS + 2))) begin
          x_lo_next[j] = x_lo_q[j] + lo_limbs_slr1_d_q[offset_j[LO_IDX_W-1:0]];
        end
      end else begin
        offset_j = j - int'(d0_slr2_q);
        if ((offset_j >= 0) && (offset_j < (WINDOW_LIMBS + 2))) begin
          x_lo_next[j] = x_lo_q[j] + lo_limbs_slr2_q[offset_j[LO_IDX_W-1:0]];
        end
      end
    end
  end

  // Per-SLR pre-registered datapath control FFs (zero soft_reset coupling into wide CE nets).
  always_ff @(posedge clk) begin
    if (!rst_n_slr0_q) begin
      x_lo_dist_slr0_q   <= 1'b0;
      x_lo_acc_en_slr0_q <= 4'h0;
      x_lo_clr_slr0_q    <= 4'hF;
    end else begin
      x_lo_dist_slr0_q   <= !soft_reset && (fsm_state_q == STATE_RUN) && red_vp_prep_pre;
      x_lo_acc_en_slr0_q <= {4{!soft_reset && x_lo_dist_slr0_q}};
      x_lo_clr_slr0_q    <= {4{soft_reset || (fsm_state_q != STATE_RUN) || (iter_phase_q == PH_STATE_DIST)}};
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n_slr1_q) begin
      x_lo_dist_slr1_q   <= 1'b0;
      x_lo_acc_en_slr1_q <= 4'h0;
      x_lo_clr_slr1_q    <= 4'hF;
      state_load_slr1_q  <= '0;
    end else begin
      x_lo_dist_slr1_q   <= !soft_reset && (fsm_state_q == STATE_RUN) && red_vp_prep_pre;
      x_lo_acc_en_slr1_q <= {4{!soft_reset && x_lo_dist_slr1_q}};
      x_lo_clr_slr1_q    <= {4{soft_reset || (fsm_state_q != STATE_RUN) || (iter_phase_q == PH_STATE_DIST)}};
      state_load_slr1_q  <= {32{!soft_reset && (fsm_state_q == STATE_RUN) && (iter_phase_q == PH_HORNER) &&
                                 (sub_q == SUB_W'(READ_PHASES + 6)) && (m_q == SLICE_W'(FOLD_FACTOR - 1))}};
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n_slr2_q) begin
      x_lo_dist_slr2_q   <= 1'b0;
      x_lo_acc_en_slr2_q <= 4'h0;
      x_lo_clr_slr2_q    <= 4'hF;
    end else begin
      x_lo_dist_slr2_q   <= !soft_reset && (fsm_state_q == STATE_RUN) && red_vp_prep_pre;
      x_lo_acc_en_slr2_q <= {4{!soft_reset && x_lo_dist_slr2_q}};
      x_lo_clr_slr2_q    <= {4{soft_reset || (fsm_state_q != STATE_RUN) || (iter_phase_q == PH_STATE_DIST)}};
    end
  end

  // Resetless per-SLR lo_limbs/d0 distribution + x_lo_q + SLR1-anchored lo_spill_q.
  always_ff @(posedge clk) begin
    if (x_lo_dist_slr0_q) begin
      lo_limbs_slr0_q <= sq_lo_slr1_q;
      d0_slr0_q       <= sq_d0_slr1_q;
    end
    if (x_lo_dist_slr1_q) begin
      lo_limbs_slr1_d_q <= sq_lo_slr1_q;
      d0_slr1_q         <= sq_d0_slr1_q;
    end
    if (x_lo_dist_slr2_q) begin
      lo_limbs_slr2_q <= sq_lo_slr1_q;
      d0_slr2_q       <= sq_d0_slr1_q;
    end

    for (int j = 0; j < COL_SLR0_END; j = j + 1) begin
      if (x_lo_clr_slr0_q[j % 4]) begin
        x_lo_q[j] <= '0;
      end else if (x_lo_acc_en_slr0_q[j % 4]) begin
        x_lo_q[j] <= x_lo_next[j];
      end
    end
    for (int j = COL_SLR0_END; j < COL_SLR1_END; j = j + 1) begin
      if (x_lo_clr_slr1_q[j % 4]) begin
        x_lo_q[j] <= '0;
      end else if (x_lo_acc_en_slr1_q[j % 4]) begin
        x_lo_q[j] <= x_lo_next[j];
      end
    end
    for (int j = COL_SLR1_END; j < BASE_LIMBS; j = j + 1) begin
      if (x_lo_clr_slr2_q[j % 4]) begin
        x_lo_q[j] <= '0;
      end else if (x_lo_acc_en_slr2_q[j % 4]) begin
        x_lo_q[j] <= x_lo_next[j];
      end
    end

    if (x_lo_clr_slr1_q[0]) begin
      lo_spill_q <= '0;
    end else if (x_lo_acc_en_slr1_q[0] && (d0_slr1_q == D0_W'(BASE_LIMBS - WINDOW_LIMBS))) begin
      lo_spill_q[0] <= lo_spill_q[0] + lo_limbs_slr1_d_q[WINDOW_LIMBS];
      lo_spill_q[1] <= lo_spill_q[1] + lo_limbs_slr1_d_q[WINDOW_LIMBS + 1];
    end
  end

  // Host STATE_LIMB writes, re-registered in SLR1 so the data fanout to all NUM_LIMBS limbs is replicated.
  always_ff @(posedge clk) begin
    state_wr_en_slr1_q   <= (fsm_state_q == STATE_IDLE) && state_wr_en;
    state_wr_idx_slr1_q  <= state_wr_idx;
    state_wr_data_slr1_q <= state_wr_data;
  end

  // SLR1-hub state_mid_q (uses replicated state_load_slr1_q). Resetless to keep ~3.3K data FFs off
  // rst_n_slr1_q: contents are undefined after reset until the host writes every STATE_LIMB.
  always_ff @(posedge clk) begin
    for (int j = 0; j < NUM_LIMBS; j = j + 1) begin
      if (state_load_slr1_q[j % 32]) begin
        state_mid_q[j] <= red_acc_q[j];
      end else if (state_wr_en_slr1_q && (state_wr_idx_slr1_q == LIMB_IDX_W'(j))) begin
        state_mid_q[j] <= state_wr_data_slr1_q;
      end
    end
  end

  // Resetless, free-running FF-to-FF state banks. state_mid_q only changes at the end of PH_STATE_NORM (or on
  // host writes while idle), so these hold still for the whole squaring without a clock enable.
  always_ff @(posedge clk) begin
    state_slr0_q <= state_mid_q;
    state_slr1_q <= state_mid_q;
    state_slr2_q <= state_mid_q;
  end

  // 2-stage registered state readback mux (16-to-1 -> RD_NUM_GRP-to-1 in SLR1).
  always_ff @(posedge clk) begin
    for (int g = 0; g < RD_NUM_GRP; g = g + 1) begin
      int idx_in;
      idx_in = (g * RD_GRP_SZ) + int'(state_rd_idx[3:0]);
      if (idx_in < NUM_LIMBS) begin
        state_rd_grp_q[g] <= state_mid_q[idx_in];
      end else begin
        state_rd_grp_q[g] <= '0;
      end
    end
    state_rd_grp_sel_q <= RD_GRP_W'(state_rd_idx >> 4);
    state_rd_oob_q     <= (int'(state_rd_idx) >= NUM_LIMBS);
  end

  // Solver control FSM (SLR1).
  always_ff @(posedge clk) begin
    if (!rst_n_slr1_q || soft_reset) begin
      fsm_state_q  <= STATE_IDLE;
      iter_phase_q <= PH_STATE_DIST;
      m_q          <= '0;
      sub_q        <= '0;
      curr_iter_q  <= 64'd0;
      chkpt_rem_q  <= 64'd0;
      iter_done_q  <= 1'b0;
    end else begin
      iter_done_q <= 1'b0;

      case (fsm_state_q)
        STATE_IDLE: begin
          if (start) begin
            curr_iter_q  <= 64'd0;
            chkpt_rem_q  <= chkpt_interval;
            iter_phase_q <= PH_STATE_DIST;
            m_q          <= '0;
            sub_q        <= '0;
            if (target_iter == 64'd0) begin
              fsm_state_q <= STATE_DONE;
            end else begin
              fsm_state_q <= STATE_RUN;
            end
          end
        end

        STATE_RUN: begin
          case (iter_phase_q)
            PH_STATE_DIST: begin
              iter_phase_q <= PH_STATE_SETTLE;
            end

            PH_STATE_SETTLE: begin
              iter_phase_q <= PH_S0_0;
            end

            PH_S0_0: begin
              iter_phase_q <= PH_S0_1;
            end

            PH_S0_1: begin
              iter_phase_q <= PH_S0_2;
            end

            PH_S0_2: begin
              iter_phase_q <= PH_S0_3;
            end

            PH_S0_3: begin
              iter_phase_q <= PH_S0_4;
            end

            PH_S0_4: begin
              iter_phase_q <= PH_S0_5;
            end

            PH_S0_5: begin
              iter_phase_q <= PH_HORNER;
              m_q          <= '0;
              sub_q        <= '0;
            end

            PH_HORNER: begin
              if (sub_q == SUB_W'(READ_PHASES + 6)) begin
                if (m_q == SLICE_W'(FOLD_FACTOR - 1)) begin
                  iter_phase_q <= PH_STATE_NORM;
                  sub_q        <= '0;
                end else begin
                  sub_q <= '0;
                  m_q   <= m_q + SLICE_W'(1);
                end
              end else begin
                sub_q <= sub_q + SUB_W'(1);
              end
            end

            PH_STATE_NORM: begin
              curr_iter_q  <= curr_iter_q + 64'd1;
              iter_done_q  <= 1'b1;
              iter_phase_q <= PH_STATE_DIST;
              m_q          <= '0;
              sub_q        <= '0;

              if ((curr_iter_q + 64'd1) >= target_iter) begin
                fsm_state_q <= STATE_DONE;
              end else if (pause_req || ((chkpt_interval != 64'd0) && (chkpt_rem_q <= 64'd1))) begin
                fsm_state_q <= STATE_PAUSED;
                chkpt_rem_q <= chkpt_interval;
              end else if (chkpt_interval != 64'd0) begin
                chkpt_rem_q <= chkpt_rem_q - 64'd1;
              end
            end

            default: begin
              iter_phase_q <= PH_STATE_DIST;
            end
          endcase
        end

        STATE_PAUSED: begin
          if (resume) begin
            iter_phase_q <= PH_STATE_DIST;
            m_q          <= '0;
            sub_q        <= '0;
            chkpt_rem_q  <= chkpt_interval;
            fsm_state_q  <= STATE_RUN;
          end
        end

        STATE_DONE: begin
          if (start) begin
            curr_iter_q  <= 64'd0;
            chkpt_rem_q  <= chkpt_interval;
            iter_phase_q <= PH_STATE_DIST;
            m_q          <= '0;
            sub_q        <= '0;
            if (target_iter == 64'd0) begin
              fsm_state_q <= STATE_DONE;
            end else begin
              fsm_state_q <= STATE_RUN;
            end
          end
        end

        default: begin
          fsm_state_q <= STATE_IDLE;
        end
      endcase
    end
  end

endmodule
