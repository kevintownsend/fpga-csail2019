`timescale 1ns/1ps
// Multi-phase Horner window modular reducer using 2-cycle TDP lookup banks
// (OREG_A/B) and registered partial column sums before 1-limb carry normalization.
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
    input  logic                                    rst_n,
    input  logic                                    rd_en,
    input  logic                                    oreg_en,
    input  logic [PHASE_W-1:0]                      rd_phase,
    input  logic                                    sum_s1_en,
    input  logic [PHASE_W-1:0]                      sum_s1_phase,
    input  logic                                    acc_sum_en,
    input  logic [PHASE_W-1:0]                      acc_phase,
    input  logic                                    acc_norm_en,
    input  logic                                    acc_clr,
    input  logic                                    is_last,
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

  logic [BASE_LIMBS-1:0][LIMB_BITS-1:0]    a_lo_comb;
  logic [BASE_LIMBS-1:0][LIMB_BITS-1:0]    a_lo_q;
  logic                                    is_last_q;
  logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0]  vp_m;
  logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0]  vp_m_q;
  logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0]  vp_to_tables;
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
          ((is_last && (u < 2)) ? V_W'(lo_spill[u]) : '0);
    end

    carry_v_comb = '0;
    for (int u = 0; u < REDUCE_LIMBS; u = u + 1) begin
      vp_m[u]      = LIMB_BITS'(v_m_comb[u][LIMB_W-1:0]) + LIMB_BITS'(carry_v_comb);
      carry_v_comb = v_m_comb[u][V_W-1 : LIMB_W];
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      a_lo_q    <= '0;
      is_last_q <= 1'b0;
      vp_m_q    <= '0;
    end else if (rd_en && (rd_phase == '0)) begin
      a_lo_q    <= a_lo_comb;
      is_last_q <= is_last;
      vp_m_q    <= vp_m;
    end
  end

  assign vp_to_tables = (rd_phase == '0) ? vp_m : vp_m_q;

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
      .clk         (clk),
      .rst_n       (rst_n),
      .wr_en       (tbl_wr_en),
      .wr_sel      (tbl_wr_sel),
      .wr_addr     (tbl_wr_addr),
      .wr_word_idx (tbl_wr_word_idx),
      .wr_data     (tbl_wr_data),
      .rd_en       (rd_en),
      .oreg_en     (oreg_en),
      .rd_phase    (rd_phase),
      .vp_limbs    (vp_to_tables),
      .port_a_out  (port_a_out),
      .port_b_out  (port_b_out)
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

      for (g_b = 0; g_b < NUM_BANKS; g_b = g_b + 1) begin : gen_bank_in
        assign sum_in[2 * g_b] =
            bank_pa_valid[g_b][sum_s1_phase] ?
            S_LIMB_W'(port_a_out[g_b][g_j * LIMB_W +: LIMB_W]) : '0;
        assign sum_in[(2 * g_b) + 1] =
            bank_pb_valid[g_b][sum_s1_phase] ?
            S_LIMB_W'(port_b_out[g_b][g_j * LIMB_W +: LIMB_W]) : '0;
      end

      assign sum_in[2 * NUM_BANKS] =
          (sum_s1_phase == '0) ? S_LIMB_W'(a_lo_q[g_j]) : '0;
      assign sum_in[(2 * NUM_BANKS) + 1] =
          ((sum_s1_phase == '0) && is_last_q) ? x_lo[g_j] : '0;

      col_compressor #(
          .NUM_INPUTS (NUM_PHASE_IN),
          .IN_W       (S_LIMB_W),
          .OUT_W      (ACC_COL_W),
          .PIPELINED  (1'b1),
          .NUM_GROUPS (4)
      ) u_col_sum (
          .clk     (clk),
          .rst_n   (rst_n),
          .en      (sum_s1_en),
          .in_vals (sum_in),
          .sum_out (phase_sum[g_j])
      );

      assign col_total[g_j] = ((acc_phase == '0) ? '0 : partial_col_q[g_j]) + phase_sum[g_j];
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

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      acc_q         <= '0;
      partial_col_q <= '0;
    end else if (acc_clr) begin
      acc_q         <= '0;
      partial_col_q <= '0;
    end else if (acc_norm_en) begin
      acc_q         <= next_acc_comb;
      partial_col_q <= '0;
    end else if (acc_sum_en) begin
      partial_col_q <= col_total;
    end
  end

endmodule
