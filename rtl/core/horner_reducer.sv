`timescale 1ns/1ps
// 2-stage Horner window modular reducer (1-cycle synchronous table read + 1-cycle accumulate).
module horner_reducer #(
    parameter int    MOD_BITS       = 3072,
    parameter int    LIMB_W         = 16,
    parameter int    REDUNDANT_BITS = 1,
    parameter int    FOLD_FACTOR    = 6,
    parameter int    TABLE_CHUNK_W  = 9,
    parameter bit    TABLE_ROM_MODE = 1'b0,
    parameter string MEM_DIR        = ".",
    parameter int    BASE_LIMBS     = MOD_BITS / LIMB_W,
    parameter int    NUM_LIMBS      = BASE_LIMBS + 1,
    parameter int    LIMB_BITS      = LIMB_W + REDUNDANT_BITS,
    parameter int    WINDOW_LIMBS   = BASE_LIMBS / FOLD_FACTOR,
    parameter int    REDUCE_LIMBS   = WINDOW_LIMBS + 3,
    parameter int    S_LIMB_W       = LIMB_W + 2,
    parameter int    NUM_CHUNKS     = csail2019_pkg::num_chunks_for_limb(LIMB_BITS, TABLE_CHUNK_W),
    parameter int    NUM_TABLES     = REDUCE_LIMBS * NUM_CHUNKS,
    parameter int    TBL_SEL_W      = csail2019_pkg::clog2_safe(NUM_TABLES),
    parameter int    ADDR_W         = TABLE_CHUNK_W,
    parameter int    WORDS_PER_ENTRY = (MOD_BITS + 31) / 32,
    parameter int    WORD_IDX_W     = csail2019_pkg::clog2_safe(WORDS_PER_ENTRY)
) (
    input  logic                                    clk,
    input  logic                                    rst_n,
    input  logic                                    rd_en,
    input  logic                                    acc_en,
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

  localparam int V_W           = S_LIMB_W + 1;
  localparam int V_CARRY_W     = V_W - LIMB_W;
  localparam int NUM_SUM_IN    = NUM_TABLES + 2;
  localparam int ACC_COL_W     = LIMB_W + clog2_safe(NUM_TABLES + 6);
  localparam int ACC_CARRY_W   = ACC_COL_W - LIMB_W;

  logic [BASE_LIMBS-1:0][LIMB_BITS-1:0] a_lo_comb;
  logic [BASE_LIMBS-1:0][LIMB_BITS-1:0] a_lo_q;
  logic                                 is_last_q;
  logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0] vp_m;
  logic [NUM_TABLES-1:0][MOD_BITS-1:0]    table_out;
  logic [BASE_LIMBS-1:0][ACC_COL_W-1:0]   col_sum;

  logic [WINDOW_LIMBS:0][LIMB_BITS-1:0]   a_hi_comb;
  logic [REDUCE_LIMBS-1:0][V_W-1:0]       v_m_comb;
  logic [V_CARRY_W-1:0]                   carry_v_comb;
  logic [ACC_CARRY_W-1:0]                 carry_acc_comb;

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

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      a_lo_q    <= '0;
      is_last_q <= 1'b0;
    end else if (rd_en) begin
      a_lo_q    <= a_lo_comb;
      is_last_q <= is_last;
    end
  end

  reduction_table_bank #(
      .MOD_BITS        (MOD_BITS),
      .LIMB_BITS       (LIMB_BITS),
      .REDUCE_LIMBS    (REDUCE_LIMBS),
      .TABLE_CHUNK_W   (TABLE_CHUNK_W),
      .TABLE_ROM_MODE  (TABLE_ROM_MODE),
      .MEM_DIR         (MEM_DIR),
      .NUM_CHUNKS      (NUM_CHUNKS),
      .NUM_TABLES      (NUM_TABLES),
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
      .vp_limbs    (vp_m),
      .table_out   (table_out)
  );

  // Stage 2: Column compression over table outputs + a_lo_q (+ x_lo on final step).
  genvar g_j;
  genvar g_t;
  generate
    for (g_j = 0; g_j < BASE_LIMBS; g_j = g_j + 1) begin : gen_col
      logic [NUM_SUM_IN-1:0][S_LIMB_W-1:0] sum_in;

      for (g_t = 0; g_t < NUM_TABLES; g_t = g_t + 1) begin : gen_tbl_in
        assign sum_in[g_t] = S_LIMB_W'(table_out[g_t][g_j * LIMB_W +: LIMB_W]);
      end
      assign sum_in[NUM_TABLES]     = S_LIMB_W'(a_lo_q[g_j]);
      assign sum_in[NUM_TABLES + 1] = is_last_q ? x_lo[g_j] : '0;

      col_compressor #(
          .NUM_INPUTS (NUM_SUM_IN),
          .IN_W       (S_LIMB_W),
          .OUT_W      (ACC_COL_W)
      ) u_col_sum (
          .in_vals (sum_in),
          .sum_out (col_sum[g_j])
      );
    end
  endgenerate

  // 1-limb local carry re-normalization -> next redundant accumulator.
  always_comb begin
    carry_acc_comb = '0;
    for (int j = 0; j < BASE_LIMBS; j = j + 1) begin
      next_acc_comb[j] = LIMB_BITS'(col_sum[j][LIMB_W-1:0]) + LIMB_BITS'(carry_acc_comb);
      carry_acc_comb   = col_sum[j][ACC_COL_W-1 : LIMB_W];
    end
    next_acc_comb[BASE_LIMBS] = LIMB_BITS'(carry_acc_comb);
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      acc_q <= '0;
    end else if (acc_clr) begin
      acc_q <= '0;
    end else if (acc_en) begin
      acc_q <= next_acc_comb;
    end
  end

endmodule
