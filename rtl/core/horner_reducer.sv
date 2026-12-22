`timescale 1ns/1ps
// Multi-phase Horner window modular reducer using 2-cycle TDP lookup banks
// (OREG_A/B) and registered partial column sums before 1-limb carry normalization.
// Uses per-SLR local rst_n/clr pipelines, per-bank per-SLR read controls (dont_touch
// to prevent cross-SLR merging), and replicated acc_* enables.
module horner_reducer #(
    parameter int    MOD_BITS        = 3072,
    parameter int    LIMB_W          = 16,
    parameter int    REDUNDANT_BITS  = 1,
    parameter int    FOLD_FACTOR     = 6,
    parameter int    TABLE_CHUNK_W   = 9,
    parameter int    READ_PHASES     = 1,
    parameter bit    TABLE_ROM_MODE  = 1'b0,
    parameter string MEM_DIR         = ".",
    parameter int    BASE_LIMBS      = MOD_BITS / LIMB_W,
    parameter int    NUM_LIMBS       = BASE_LIMBS + 1,
    parameter int    LIMB_BITS       = LIMB_W + REDUNDANT_BITS,
    parameter int    WINDOW_LIMBS    = BASE_LIMBS / FOLD_FACTOR,
    parameter int    REDUCE_LIMBS    = WINDOW_LIMBS + 3,
    parameter int    S_LIMB_W        = LIMB_W + 2,
    parameter int    NUM_CHUNKS      = csail2019_pkg::num_chunks_for_limb(LIMB_BITS, TABLE_CHUNK_W),
    parameter int    NUM_TABLES      = REDUCE_LIMBS * NUM_CHUNKS,
    parameter int    NUM_BANKS       = csail2019_pkg::num_table_banks(NUM_TABLES, READ_PHASES),
    parameter int    PHASE_W         = csail2019_pkg::clog2_safe(READ_PHASES),
    parameter int    TBL_SEL_W       = csail2019_pkg::clog2_safe(NUM_TABLES),
    parameter int    ADDR_W          = TABLE_CHUNK_W,
    parameter int    WORDS_PER_ENTRY = (MOD_BITS + 31) / 32,
    parameter int    WORD_IDX_W      = csail2019_pkg::clog2_safe(WORDS_PER_ENTRY)
) (
    input  logic                                    clk,
    input  logic                                    rst_n_slr0,
    input  logic                                    rst_n_slr1,
    input  logic                                    rst_n_slr2,
    // Pre-registered schedule inputs (replicated locally per SLR)
    input  logic                                    vp_prep_pre,
    input  logic                                    rd_en_pre,
    input  logic [PHASE_W-1:0]                      rd_phase_pre,
    input  logic                                    is_last_pre,
    input  logic                                    clr_pre,
    input  logic [REDUCE_LIMBS-1:0][S_LIMB_W-1:0]   hi_limbs,
    input  logic [1:0][S_LIMB_W-1:0]                lo_spill,
    input  logic [BASE_LIMBS-1:0][S_LIMB_W-1:0]     x_lo,
    // Runtime table write interface
    input  logic                                    tbl_wr_en,
    input  logic [TBL_SEL_W-1:0]                    tbl_wr_sel,
    input  logic [ADDR_W-1:0]                       tbl_wr_addr,
    input  logic [WORD_IDX_W-1:0]                   tbl_wr_word_idx,
    input  logic [31:0]                             tbl_wr_data,
    // Accumulator outputs
    output logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]     acc_q,
    output logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]     next_acc_comb
);

  import csail2019_pkg::*;

  localparam int SLOTS_PER_BANK = 2 * READ_PHASES;
  localparam int V_W            = S_LIMB_W + 1;
  localparam int V_CARRY_W      = V_W - LIMB_W;
  localparam int NUM_PHASE_IN   = (2 * NUM_BANKS) + 2;
  localparam int ACC_COL_W      = LIMB_W + clog2_safe(NUM_TABLES + 6);
  localparam int ACC_CARRY_W    = ACC_COL_W - LIMB_W;
  localparam int COL_SLR0_END   = (BASE_LIMBS == 192) ? 63  : ((BASE_LIMBS >= 3) ? ((BASE_LIMBS + 2) / 3) : 1);
  localparam int COL_SLR1_END   = (BASE_LIMBS == 192) ? 126 : ((BASE_LIMBS >= 3) ? (((2 * BASE_LIMBS) + 1) / 3) : BASE_LIMBS);

  // Per-SLR local clr hubs (fo = 3 on clr_pre).
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic clr_slr0_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic clr_slr1_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic clr_slr2_q;

  always_ff @(posedge clk) begin
    if (!rst_n_slr0) begin
      clr_slr0_q <= 1'b1;
    end else begin
      clr_slr0_q <= clr_pre;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n_slr1) begin
      clr_slr1_q <= 1'b1;
    end else begin
      clr_slr1_q <= clr_pre;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n_slr2) begin
      clr_slr2_q <= 1'b1;
    end else begin
      clr_slr2_q <= clr_pre;
    end
  end

  // Per-bank per-SLR read controls (dont_touch prevents opt_design merging rd_phase across SLRs).
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [NUM_BANKS-1:0]              rd_en_slr0_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [NUM_BANKS-1:0]              rd_en_slr1_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [NUM_BANKS-1:0]              rd_en_slr2_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [NUM_BANKS-1:0][PHASE_W-1:0] rd_phase_slr0_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [NUM_BANKS-1:0][PHASE_W-1:0] rd_phase_slr1_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [NUM_BANKS-1:0][PHASE_W-1:0] rd_phase_slr2_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [NUM_BANKS-1:0]              oreg_en_slr0_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [NUM_BANKS-1:0]              oreg_en_slr1_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [NUM_BANKS-1:0]              oreg_en_slr2_q;

  // Per-SLR local control shift-register pipelines (avoids SLR0->SLR2->SLR0 control bounce).
  (* equivalent_register_removal = "no" *) logic               vp_prep_slr0_q;
  (* equivalent_register_removal = "no" *) logic               vp_prep_slr1_q;
  (* equivalent_register_removal = "no" *) logic               vp_prep_slr2_q;
  (* equivalent_register_removal = "no" *) logic               vp_dist_slr0_q;
  (* equivalent_register_removal = "no" *) logic               vp_dist_slr1_q;
  (* equivalent_register_removal = "no" *) logic               vp_dist_slr2_q;
  (* equivalent_register_removal = "no" *) logic               is_last_slr0_q;
  (* equivalent_register_removal = "no" *) logic               is_last_slr1_q;
  (* equivalent_register_removal = "no" *) logic               is_last_slr2_q;
  (* equivalent_register_removal = "no" *) logic               oreg_en_col_slr0_q;
  (* equivalent_register_removal = "no" *) logic               oreg_en_col_slr1_q;
  (* equivalent_register_removal = "no" *) logic               oreg_en_col_slr2_q;
  (* equivalent_register_removal = "no" *) logic [PHASE_W-1:0] oreg_phase_slr0_q;
  (* equivalent_register_removal = "no" *) logic [PHASE_W-1:0] oreg_phase_slr1_q;
  (* equivalent_register_removal = "no" *) logic [PHASE_W-1:0] oreg_phase_slr2_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s1_en_slr0_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s1_en_slr1_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s1_en_slr2_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic [PHASE_W-1:0] sum_s1_phase_slr0_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic [PHASE_W-1:0] sum_s1_phase_slr1_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic [PHASE_W-1:0] sum_s1_phase_slr2_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s1_ph0_slr0_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s1_ph0_slr1_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s1_ph0_slr2_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s1_ph0_last_slr0_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s1_ph0_last_slr1_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s1_ph0_last_slr2_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s2_en_slr0_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s2_en_slr1_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic               sum_s2_en_slr2_q;
  (* equivalent_register_removal = "no" *)                  logic [PHASE_W-1:0] sum_s2_phase_slr0_q;
  (* equivalent_register_removal = "no" *)                  logic [PHASE_W-1:0] sum_s2_phase_slr1_q;
  (* equivalent_register_removal = "no" *)                  logic [PHASE_W-1:0] sum_s2_phase_slr2_q;
  (* equivalent_register_removal = "no" *)                  logic [3:0]         acc_sum_en_slr0_q;
  (* equivalent_register_removal = "no" *)                  logic [3:0]         acc_sum_en_slr1_q;
  (* equivalent_register_removal = "no" *)                  logic [3:0]         acc_sum_en_slr2_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic [PHASE_W-1:0] acc_phase_slr0_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic [PHASE_W-1:0] acc_phase_slr1_q;
  (* equivalent_register_removal = "no", max_fanout = 64 *) logic [PHASE_W-1:0] acc_phase_slr2_q;
  (* equivalent_register_removal = "no" *) logic [3:0]         acc_norm_en_slr0_q;
  (* equivalent_register_removal = "no" *) logic [3:0]         acc_norm_en_slr1_q;
  (* equivalent_register_removal = "no" *) logic [3:0]         acc_norm_en_slr2_q;
  (* equivalent_register_removal = "no" *) logic [3:0]         acc_clr_slr0_q;
  (* equivalent_register_removal = "no" *) logic [3:0]         acc_clr_slr1_q;
  (* equivalent_register_removal = "no" *) logic [3:0]         acc_clr_slr2_q;

  // SLR0 local control pipeline
  always_ff @(posedge clk) begin
    if (!rst_n_slr0 || clr_slr0_q) begin
      vp_prep_slr0_q         <= 1'b0;
      vp_dist_slr0_q         <= 1'b0;
      rd_en_slr0_q           <= '0;
      rd_phase_slr0_q        <= '0;
      oreg_en_slr0_q         <= '0;
      is_last_slr0_q         <= 1'b0;
      oreg_en_col_slr0_q     <= 1'b0;
      oreg_phase_slr0_q      <= '0;
      sum_s1_en_slr0_q       <= 1'b0;
      sum_s1_phase_slr0_q    <= '0;
      sum_s1_ph0_slr0_q      <= 1'b0;
      sum_s1_ph0_last_slr0_q <= 1'b0;
      sum_s2_en_slr0_q       <= 1'b0;
      sum_s2_phase_slr0_q    <= '0;
      acc_sum_en_slr0_q      <= 4'h0;
      acc_phase_slr0_q       <= '0;
      acc_norm_en_slr0_q     <= 4'h0;
      acc_clr_slr0_q         <= 4'hF;
    end else begin
      vp_prep_slr0_q <= vp_prep_pre;
      vp_dist_slr0_q <= vp_prep_slr0_q;
      for (int b_i = 0; b_i < NUM_BANKS; b_i = b_i + 1) begin
        rd_en_slr0_q[b_i]    <= rd_en_pre;
        rd_phase_slr0_q[b_i] <= rd_phase_pre;
        oreg_en_slr0_q[b_i]  <= rd_en_slr0_q[b_i];
      end
      if (vp_prep_pre) begin
        is_last_slr0_q <= is_last_pre;
      end

      oreg_en_col_slr0_q     <= rd_en_slr0_q[0];
      oreg_phase_slr0_q      <= rd_phase_slr0_q[0];
      sum_s1_en_slr0_q       <= oreg_en_col_slr0_q;
      sum_s1_phase_slr0_q    <= oreg_phase_slr0_q;
      sum_s1_ph0_slr0_q      <= oreg_en_col_slr0_q && (oreg_phase_slr0_q == '0);
      sum_s1_ph0_last_slr0_q <= oreg_en_col_slr0_q && (oreg_phase_slr0_q == '0) && is_last_slr0_q;
      sum_s2_en_slr0_q       <= sum_s1_en_slr0_q;
      sum_s2_phase_slr0_q    <= sum_s1_phase_slr0_q;
      acc_sum_en_slr0_q      <= {4{sum_s2_en_slr0_q}};
      acc_phase_slr0_q       <= sum_s2_phase_slr0_q;
      acc_norm_en_slr0_q     <= {4{acc_sum_en_slr0_q[0] && (acc_phase_slr0_q == PHASE_W'(READ_PHASES - 1))}};
      acc_clr_slr0_q         <= 4'h0;
    end
  end

  // SLR1 local control pipeline
  always_ff @(posedge clk) begin
    if (!rst_n_slr1 || clr_slr1_q) begin
      vp_prep_slr1_q         <= 1'b0;
      vp_dist_slr1_q         <= 1'b0;
      rd_en_slr1_q           <= '0;
      rd_phase_slr1_q        <= '0;
      oreg_en_slr1_q         <= '0;
      is_last_slr1_q         <= 1'b0;
      oreg_en_col_slr1_q     <= 1'b0;
      oreg_phase_slr1_q      <= '0;
      sum_s1_en_slr1_q       <= 1'b0;
      sum_s1_phase_slr1_q    <= '0;
      sum_s1_ph0_slr1_q      <= 1'b0;
      sum_s1_ph0_last_slr1_q <= 1'b0;
      sum_s2_en_slr1_q       <= 1'b0;
      sum_s2_phase_slr1_q    <= '0;
      acc_sum_en_slr1_q      <= 4'h0;
      acc_phase_slr1_q       <= '0;
      acc_norm_en_slr1_q     <= 4'h0;
      acc_clr_slr1_q         <= 4'hF;
    end else begin
      vp_prep_slr1_q <= vp_prep_pre;
      vp_dist_slr1_q <= vp_prep_slr1_q;
      for (int b_i = 0; b_i < NUM_BANKS; b_i = b_i + 1) begin
        rd_en_slr1_q[b_i]    <= rd_en_pre;
        rd_phase_slr1_q[b_i] <= rd_phase_pre;
        oreg_en_slr1_q[b_i]  <= rd_en_slr1_q[b_i];
      end
      if (vp_prep_pre) begin
        is_last_slr1_q <= is_last_pre;
      end

      oreg_en_col_slr1_q     <= rd_en_slr1_q[0];
      oreg_phase_slr1_q      <= rd_phase_slr1_q[0];
      sum_s1_en_slr1_q       <= oreg_en_col_slr1_q;
      sum_s1_phase_slr1_q    <= oreg_phase_slr1_q;
      sum_s1_ph0_slr1_q      <= oreg_en_col_slr1_q && (oreg_phase_slr1_q == '0);
      sum_s1_ph0_last_slr1_q <= oreg_en_col_slr1_q && (oreg_phase_slr1_q == '0) && is_last_slr1_q;
      sum_s2_en_slr1_q       <= sum_s1_en_slr1_q;
      sum_s2_phase_slr1_q    <= sum_s1_phase_slr1_q;
      acc_sum_en_slr1_q      <= {4{sum_s2_en_slr1_q}};
      acc_phase_slr1_q       <= sum_s2_phase_slr1_q;
      acc_norm_en_slr1_q     <= {4{acc_sum_en_slr1_q[0] && (acc_phase_slr1_q == PHASE_W'(READ_PHASES - 1))}};
      acc_clr_slr1_q         <= 4'h0;
    end
  end

  // SLR2 local control pipeline
  always_ff @(posedge clk) begin
    if (!rst_n_slr2 || clr_slr2_q) begin
      vp_prep_slr2_q         <= 1'b0;
      vp_dist_slr2_q         <= 1'b0;
      rd_en_slr2_q           <= '0;
      rd_phase_slr2_q        <= '0;
      oreg_en_slr2_q         <= '0;
      is_last_slr2_q         <= 1'b0;
      oreg_en_col_slr2_q     <= 1'b0;
      oreg_phase_slr2_q      <= '0;
      sum_s1_en_slr2_q       <= 1'b0;
      sum_s1_phase_slr2_q    <= '0;
      sum_s1_ph0_slr2_q      <= 1'b0;
      sum_s1_ph0_last_slr2_q <= 1'b0;
      sum_s2_en_slr2_q       <= 1'b0;
      sum_s2_phase_slr2_q    <= '0;
      acc_sum_en_slr2_q      <= 4'h0;
      acc_phase_slr2_q       <= '0;
      acc_norm_en_slr2_q     <= 4'h0;
      acc_clr_slr2_q         <= 4'hF;
    end else begin
      vp_prep_slr2_q <= vp_prep_pre;
      vp_dist_slr2_q <= vp_prep_slr2_q;
      for (int b_i = 0; b_i < NUM_BANKS; b_i = b_i + 1) begin
        rd_en_slr2_q[b_i]    <= rd_en_pre;
        rd_phase_slr2_q[b_i] <= rd_phase_pre;
        oreg_en_slr2_q[b_i]  <= rd_en_slr2_q[b_i];
      end
      if (vp_prep_pre) begin
        is_last_slr2_q <= is_last_pre;
      end

      oreg_en_col_slr2_q     <= rd_en_slr2_q[0];
      oreg_phase_slr2_q      <= rd_phase_slr2_q[0];
      sum_s1_en_slr2_q       <= oreg_en_col_slr2_q;
      sum_s1_phase_slr2_q    <= oreg_phase_slr2_q;
      sum_s1_ph0_slr2_q      <= oreg_en_col_slr2_q && (oreg_phase_slr2_q == '0);
      sum_s1_ph0_last_slr2_q <= oreg_en_col_slr2_q && (oreg_phase_slr2_q == '0) && is_last_slr2_q;
      sum_s2_en_slr2_q       <= sum_s1_en_slr2_q;
      sum_s2_phase_slr2_q    <= sum_s1_phase_slr2_q;
      acc_sum_en_slr2_q      <= {4{sum_s2_en_slr2_q}};
      acc_phase_slr2_q       <= sum_s2_phase_slr2_q;
      acc_norm_en_slr2_q     <= {4{acc_sum_en_slr2_q[0] && (acc_phase_slr2_q == PHASE_W'(READ_PHASES - 1))}};
      acc_clr_slr2_q         <= 4'h0;
    end
  end

  logic [BASE_LIMBS-1:0][LIMB_BITS-1:0]    a_lo_comb;
  logic [BASE_LIMBS-1:0][LIMB_BITS-1:0]    a_lo_q;
  logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0]  vp_m;
  // 2-stage SLR1-hub vp_m pipeline: max 1 SLR hop, 0 logic into URAM288 ADDR pins.
  (* equivalent_register_removal = "no" *) logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0] vp_m_slr1_q;
  (* equivalent_register_removal = "no" *) logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0] vp_m_slr0_q;
  (* equivalent_register_removal = "no" *) logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0] vp_m_slr1_d_q;
  (* equivalent_register_removal = "no" *) logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0] vp_m_slr2_q;
  logic [NUM_BANKS-1:0][MOD_BITS-1:0]      port_a_out;
  logic [NUM_BANKS-1:0][MOD_BITS-1:0]      port_b_out;
  logic [BASE_LIMBS-1:0][ACC_COL_W-1:0]    phase_sum;
  logic [BASE_LIMBS-1:0][ACC_COL_W-1:0]    partial_col_q;
  logic [BASE_LIMBS-1:0][ACC_COL_W-1:0]    col_total;

  logic [WINDOW_LIMBS:0][LIMB_BITS-1:0]    a_hi_comb;
  logic [REDUCE_LIMBS-1:0][V_W-1:0]        v_m_comb;
  logic [V_CARRY_W-1:0]                    carry_v_comb;
  logic [ACC_CARRY_W-1:0]                  carry_acc_comb;

  // Stage 1: Horner shift of acc_q by WINDOW_LIMBS and 1-limb carry split V_m -> V'_m.
  always_comb begin
    for (int j = 0; j < BASE_LIMBS; j = j + 1) begin
      if (j < WINDOW_LIMBS) begin
        a_lo_comb[j] = '0;
      end else begin
        a_lo_comb[j] = acc_q[j - WINDOW_LIMBS];
      end
    end

    for (int u = 0; u <= WINDOW_LIMBS; u = u + 1) begin
      a_hi_comb[u] = acc_q[(BASE_LIMBS - WINDOW_LIMBS) + u];
    end

    for (int u = 0; u < REDUCE_LIMBS; u = u + 1) begin
      v_m_comb[u] =
          V_W'(hi_limbs[u]) +
          ((u <= WINDOW_LIMBS) ? V_W'(a_hi_comb[u]) : '0) +
          ((is_last_slr1_q && (u < 2)) ? V_W'(lo_spill[u]) : '0);
    end

    carry_v_comb = '0;
    for (int u = 0; u < REDUCE_LIMBS; u = u + 1) begin
      vp_m[u]      = LIMB_BITS'(v_m_comb[u][LIMB_W-1:0]) + LIMB_BITS'(carry_v_comb);
      carry_v_comb = v_m_comb[u][V_W-1 : LIMB_W];
    end
  end

  always_ff @(posedge clk) begin
    for (int j = 0; j < BASE_LIMBS; j = j + 1) begin
      if (j < COL_SLR0_END) begin
        if (vp_prep_slr0_q) begin
          a_lo_q[j] <= a_lo_comb[j];
        end
      end else if (j < COL_SLR1_END) begin
        if (vp_prep_slr1_q) begin
          a_lo_q[j] <= a_lo_comb[j];
        end
      end else begin
        if (vp_prep_slr2_q) begin
          a_lo_q[j] <= a_lo_comb[j];
        end
      end
    end

    if (vp_prep_slr1_q) begin
      vp_m_slr1_q <= vp_m;
    end
    if (vp_dist_slr0_q) begin
      vp_m_slr0_q <= vp_m_slr1_q;
    end
    if (vp_dist_slr1_q) begin
      vp_m_slr1_d_q <= vp_m_slr1_q;
    end
    if (vp_dist_slr2_q) begin
      vp_m_slr2_q <= vp_m_slr1_q;
    end
  end

  reduction_table_bank #(
      .MOD_BITS        (MOD_BITS),
      .LIMB_BITS       (LIMB_BITS),
      .REDUCE_LIMBS    (REDUCE_LIMBS),
      .TABLE_CHUNK_W   (TABLE_CHUNK_W),
      .READ_PHASES     (READ_PHASES),
      .TABLE_ROM_MODE  (TABLE_ROM_MODE),
      .MEM_DIR         (MEM_DIR),
      .NUM_CHUNKS      (NUM_CHUNKS),
      .NUM_TABLES      (NUM_TABLES),
      .NUM_BANKS       (NUM_BANKS),
      .PHASE_W         (PHASE_W),
      .TBL_SEL_W       (TBL_SEL_W),
      .ADDR_W          (ADDR_W),
      .WORDS_PER_ENTRY (WORDS_PER_ENTRY),
      .WORD_IDX_W      (WORD_IDX_W)
  ) u_tables (
      .clk           (clk),
      .rst_n_slr0    (rst_n_slr0),
      .rst_n_slr1    (rst_n_slr1),
      .rst_n_slr2    (rst_n_slr2),
      .wr_en         (tbl_wr_en),
      .wr_sel        (tbl_wr_sel),
      .wr_addr       (tbl_wr_addr),
      .wr_word_idx   (tbl_wr_word_idx),
      .wr_data       (tbl_wr_data),
      .rd_en_slr0    (rd_en_slr0_q),
      .rd_en_slr1    (rd_en_slr1_q),
      .rd_en_slr2    (rd_en_slr2_q),
      .oreg_en_slr0  (oreg_en_slr0_q),
      .oreg_en_slr1  (oreg_en_slr1_q),
      .oreg_en_slr2  (oreg_en_slr2_q),
      .rd_phase_slr0 (rd_phase_slr0_q),
      .rd_phase_slr1 (rd_phase_slr1_q),
      .rd_phase_slr2 (rd_phase_slr2_q),
      .vp_limbs_slr0 (vp_m_slr0_q),
      .vp_limbs_slr1 (vp_m_slr1_d_q),
      .vp_limbs_slr2 (vp_m_slr2_q),
      .port_a_out    (port_a_out),
      .port_b_out    (port_b_out)
  );

  // Precompute valid slot bitmasks per bank across all READ_PHASES.
  logic [NUM_BANKS-1:0][READ_PHASES-1:0] bank_pa_valid;
  logic [NUM_BANKS-1:0][READ_PHASES-1:0] bank_pb_valid;

  genvar g_b;
  genvar g_ph;
  generate
    for (g_b = 0; g_b < NUM_BANKS; g_b = g_b + 1) begin : gen_valid_mask
      for (g_ph = 0; g_ph < READ_PHASES; g_ph = g_ph + 1) begin : gen_valid_ph
        localparam int TBL_A = (g_b * SLOTS_PER_BANK) + (2 * g_ph);
        localparam int TBL_B = (g_b * SLOTS_PER_BANK) + (2 * g_ph) + 1;
        assign bank_pa_valid[g_b][g_ph] = (TBL_A < NUM_TABLES);
        assign bank_pb_valid[g_b][g_ph] = (TBL_B < NUM_TABLES);
      end
    end
  endgenerate

  // Stage 3: Pipelined column compression from OREG outputs + a_lo_q + x_lo into partial_col_q.
  genvar g_j;
  generate
    for (g_j = 0; g_j < BASE_LIMBS; g_j = g_j + 1) begin : gen_col
      logic [NUM_PHASE_IN-1:0][S_LIMB_W-1:0] sum_in;
      logic                                  col_rst_n;
      logic                                  col_sum_s1_en;
      logic                                  col_sum_s2_en;
      logic [PHASE_W-1:0]                    col_sum_s1_phase;
      logic                                  col_sum_s1_ph0;
      logic                                  col_sum_s1_ph0_last;
      logic [PHASE_W-1:0]                    col_acc_phase;

      if (g_j < COL_SLR0_END) begin : gen_col_ctrl_slr0
        assign col_rst_n           = rst_n_slr0;
        assign col_sum_s1_en       = sum_s1_en_slr0_q;
        assign col_sum_s2_en       = sum_s2_en_slr0_q;
        assign col_sum_s1_phase    = sum_s1_phase_slr0_q;
        assign col_sum_s1_ph0      = sum_s1_ph0_slr0_q;
        assign col_sum_s1_ph0_last = sum_s1_ph0_last_slr0_q;
        assign col_acc_phase       = acc_phase_slr0_q;
      end else if (g_j < COL_SLR1_END) begin : gen_col_ctrl_slr1
        assign col_rst_n           = rst_n_slr1;
        assign col_sum_s1_en       = sum_s1_en_slr1_q;
        assign col_sum_s2_en       = sum_s2_en_slr1_q;
        assign col_sum_s1_phase    = sum_s1_phase_slr1_q;
        assign col_sum_s1_ph0      = sum_s1_ph0_slr1_q;
        assign col_sum_s1_ph0_last = sum_s1_ph0_last_slr1_q;
        assign col_acc_phase       = acc_phase_slr1_q;
      end else begin : gen_col_ctrl_slr2
        assign col_rst_n           = rst_n_slr2;
        assign col_sum_s1_en       = sum_s1_en_slr2_q;
        assign col_sum_s2_en       = sum_s2_en_slr2_q;
        assign col_sum_s1_phase    = sum_s1_phase_slr2_q;
        assign col_sum_s1_ph0      = sum_s1_ph0_slr2_q;
        assign col_sum_s1_ph0_last = sum_s1_ph0_last_slr2_q;
        assign col_acc_phase       = acc_phase_slr2_q;
      end

      for (g_b = 0; g_b < NUM_BANKS; g_b = g_b + 1) begin : gen_bank_in
        assign sum_in[2 * g_b] =
            bank_pa_valid[g_b][col_sum_s1_phase] ?
            S_LIMB_W'(port_a_out[g_b][g_j * LIMB_W +: LIMB_W]) : '0;
        assign sum_in[(2 * g_b) + 1] =
            bank_pb_valid[g_b][col_sum_s1_phase] ?
            S_LIMB_W'(port_b_out[g_b][g_j * LIMB_W +: LIMB_W]) : '0;
      end

      assign sum_in[2 * NUM_BANKS] =
          col_sum_s1_ph0 ? S_LIMB_W'(a_lo_q[g_j]) : '0;
      assign sum_in[(2 * NUM_BANKS) + 1] =
          col_sum_s1_ph0_last ? x_lo[g_j] : '0;

      col_compressor #(
          .NUM_INPUTS    (NUM_PHASE_IN),
          .IN_W          (S_LIMB_W),
          .OUT_W         (ACC_COL_W),
          .PIPELINED     (1'b1),
          .NUM_GROUPS    (10),
          .PIPE_STAGES   (2),
          .NUM_GROUPS_S2 (4)
      ) u_col_sum (
          .clk     (clk),
          .rst_n   (col_rst_n),
          .en      (col_sum_s1_en),
          .en_s2   (col_sum_s2_en),
          .in_vals (sum_in),
          .sum_out (phase_sum[g_j])
      );

      assign col_total[g_j] = ((col_acc_phase == '0) ? '0 : partial_col_q[g_j]) + phase_sum[g_j];
    end
  endgenerate

  // Stage 4: 1-limb local carry re-normalization from registered partial_col_q.
  always_comb begin
    carry_acc_comb = '0;
    for (int j = 0; j < BASE_LIMBS; j = j + 1) begin
      next_acc_comb[j] = LIMB_BITS'(partial_col_q[j][LIMB_W-1:0]) + LIMB_BITS'(carry_acc_comb);
      carry_acc_comb   = partial_col_q[j][ACC_COL_W-1 : LIMB_W];
    end
    next_acc_comb[BASE_LIMBS] = LIMB_BITS'(carry_acc_comb);
  end

  // Resetless data registers cleared strictly by replicated per-SLR acc_clr_slr*_q[3:0].
  always_ff @(posedge clk) begin
    for (int j = 0; j < COL_SLR0_END; j = j + 1) begin
      if (acc_clr_slr0_q[j % 4]) begin
        acc_q[j]         <= '0;
        partial_col_q[j] <= '0;
      end else if (acc_norm_en_slr0_q[j % 4]) begin
        acc_q[j]         <= next_acc_comb[j];
        partial_col_q[j] <= '0;
      end else if (acc_sum_en_slr0_q[j % 4]) begin
        partial_col_q[j] <= col_total[j];
      end
    end

    for (int j = COL_SLR0_END; j < COL_SLR1_END; j = j + 1) begin
      if (acc_clr_slr1_q[j % 4]) begin
        acc_q[j]         <= '0;
        partial_col_q[j] <= '0;
      end else if (acc_norm_en_slr1_q[j % 4]) begin
        acc_q[j]         <= next_acc_comb[j];
        partial_col_q[j] <= '0;
      end else if (acc_sum_en_slr1_q[j % 4]) begin
        partial_col_q[j] <= col_total[j];
      end
    end

    for (int j = COL_SLR1_END; j < BASE_LIMBS; j = j + 1) begin
      if (acc_clr_slr2_q[j % 4]) begin
        acc_q[j]         <= '0;
        partial_col_q[j] <= '0;
      end else if (acc_norm_en_slr2_q[j % 4]) begin
        acc_q[j]         <= next_acc_comb[j];
        partial_col_q[j] <= '0;
      end else if (acc_sum_en_slr2_q[j % 4]) begin
        partial_col_q[j] <= col_total[j];
      end
    end

    if (acc_clr_slr2_q[0]) begin
      acc_q[BASE_LIMBS] <= '0;
    end else if (acc_norm_en_slr2_q[0]) begin
      acc_q[BASE_LIMBS] <= next_acc_comb[BASE_LIMBS];
    end
  end

endmodule
