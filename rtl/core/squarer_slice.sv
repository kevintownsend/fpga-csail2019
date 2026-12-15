`timescale 1ns/1ps
// Multi-cycle symmetric column-paired squarer slice.
// Computes upper window H_m and lower window L_m for slice m in 0 .. FOLD_FACTOR - 1.
module squarer_slice #(
    parameter int BASE_LIMBS     = 192,
    parameter int LIMB_W         = 16,
    parameter int REDUNDANT_BITS = 1,
    parameter int FOLD_FACTOR    = 6,
    parameter int NUM_LIMBS      = BASE_LIMBS + 1,
    parameter int LIMB_BITS      = LIMB_W + REDUNDANT_BITS,
    parameter int WINDOW_LIMBS   = BASE_LIMBS / FOLD_FACTOR,
    parameter int REDUCE_LIMBS   = WINDOW_LIMBS + 3,
    parameter int S_LIMB_W       = LIMB_W + 2,
    parameter int SLICE_W        = csail2019_pkg::clog2_safe(FOLD_FACTOR),
    parameter int D0_W           = csail2019_pkg::clog2_safe(BASE_LIMBS)
) (
    input  logic                                    clk,
    input  logic                                    rst_n,
    input  logic                                    en,
    input  logic [SLICE_W-1:0]                      slice_m,
    input  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]     limbs_in,
    output logic [D0_W-1:0]                         d0_q,
    output logic [REDUCE_LIMBS-1:0][S_LIMB_W-1:0]   hi_limbs_q,
    output logic [WINDOW_LIMBS+1:0][S_LIMB_W-1:0]   lo_limbs_q
);

  import csail2019_pkg::*;

  localparam int PROD_W       = (2 * LIMB_BITS) + 1;
  localparam int COL_SUM_W    = (2 * LIMB_BITS) + clog2_safe(NUM_LIMBS);
  localparam int PADDED_COL_W = (COL_SUM_W > (3 * LIMB_W)) ? COL_SUM_W : (3 * LIMB_W);
  localparam int LIMB_IDX_W   = clog2_safe(NUM_LIMBS);

  logic [WINDOW_LIMBS-1:0][COL_SUM_W-1:0] p_lo_col;
  logic [WINDOW_LIMBS-1:0][COL_SUM_W-1:0] p_hi_col;
  logic [COL_SUM_W-1:0]                   p_top_col;

  int d0_comb;
  assign d0_comb = (FOLD_FACTOR - 1 - int'(slice_m)) * WINDOW_LIMBS;

  // Parity-balanced paired tiles: tile u evaluates lower column (d0 + u) and
  // upper column (BASE_LIMBS + d0 + u) sharing T_DSPS multipliers.
  genvar g_u;
  genvar g_p;
  generate
    for (g_u = 0; g_u < WINDOW_LIMBS; g_u = g_u + 1) begin : gen_tile
      localparam int T_DSPS = tile_dsp_count(BASE_LIMBS, WINDOW_LIMBS, g_u);

      logic [T_DSPS-1:0][LIMB_BITS-1:0] mul_a;
      logic [T_DSPS-1:0][LIMB_BITS-1:0] mul_b;
      logic [T_DSPS-1:0]                mul_dbl;
      logic [T_DSPS-1:0][PROD_W-1:0]    mul_prod;
      logic [T_DSPS-1:0]                is_lo;
      logic [T_DSPS-1:0]                is_hi;
      logic [T_DSPS-1:0][PROD_W-1:0]    lo_prods;
      logic [T_DSPS-1:0][PROD_W-1:0]    hi_prods;

      always_comb begin
        int k_lo;
        int k_hi;
        int i_min_lo;
        int i_max_lo;
        int lo_cnt;
        int i_min_hi;
        int i_max_hi;
        int hi_cnt;
        int idx_i;
        int idx_j;

        idx_i    = 0;
        idx_j    = 0;
        mul_a    = '0;
        mul_b    = '0;
        mul_dbl  = '0;
        is_lo    = '0;
        is_hi    = '0;

        k_lo     = d0_comb + g_u;
        k_hi     = BASE_LIMBS + d0_comb + g_u;
        i_min_lo = col_pair_imin(NUM_LIMBS, k_lo);
        i_max_lo = k_lo / 2;
        lo_cnt   = (i_max_lo >= i_min_lo) ? (i_max_lo - i_min_lo + 1) : 0;
        i_min_hi = col_pair_imin(NUM_LIMBS, k_hi);
        i_max_hi = k_hi / 2;
        hi_cnt   = (i_max_hi >= i_min_hi) ? (i_max_hi - i_min_hi + 1) : 0;

        for (int p = 0; p < T_DSPS; p = p + 1) begin
          if (p < lo_cnt) begin
            idx_i      = i_min_lo + p;
            idx_j      = k_lo - idx_i;
            mul_a[p]   = limbs_in[idx_i[LIMB_IDX_W-1:0]];
            mul_b[p]   = limbs_in[idx_j[LIMB_IDX_W-1:0]];
            mul_dbl[p] = (idx_i != idx_j);
            is_lo[p]   = 1'b1;
            is_hi[p]   = 1'b0;
          end else if (p < (lo_cnt + hi_cnt)) begin
            idx_i      = i_min_hi + (p - lo_cnt);
            idx_j      = k_hi - idx_i;
            mul_a[p]   = limbs_in[idx_i[LIMB_IDX_W-1:0]];
            mul_b[p]   = limbs_in[idx_j[LIMB_IDX_W-1:0]];
            mul_dbl[p] = (idx_i != idx_j);
            is_lo[p]   = 1'b0;
            is_hi[p]   = 1'b1;
          end else begin
            mul_a[p]   = '0;
            mul_b[p]   = '0;
            mul_dbl[p] = 1'b0;
            is_lo[p]   = 1'b0;
            is_hi[p]   = 1'b0;
          end
        end
      end

      for (g_p = 0; g_p < T_DSPS; g_p = g_p + 1) begin : gen_mul
        limb_mul_dsp48 #(
            .LIMB_BITS  (LIMB_BITS),
            .REGISTERED (1'b0),
            .PROD_W     (PROD_W)
        ) u_mul (
            .clk   (clk),
            .rst_n (rst_n),
            .en    (en),
            .a     (mul_a[g_p]),
            .b     (mul_b[g_p]),
            .dbl   (mul_dbl[g_p]),
            .prod  (mul_prod[g_p])
        );

        assign lo_prods[g_p] = is_lo[g_p] ? mul_prod[g_p] : '0;
        assign hi_prods[g_p] = is_hi[g_p] ? mul_prod[g_p] : '0;
      end

      col_compressor #(
          .NUM_INPUTS (T_DSPS),
          .IN_W       (PROD_W),
          .OUT_W      (COL_SUM_W)
      ) u_lo_sum (
          .in_vals (lo_prods),
          .sum_out (p_lo_col[g_u])
      );

      col_compressor #(
          .NUM_INPUTS (T_DSPS),
          .IN_W       (PROD_W),
          .OUT_W      (COL_SUM_W)
      ) u_hi_sum (
          .in_vals (hi_prods),
          .sum_out (p_hi_col[g_u])
      );
    end
  endgenerate

  // Top-most column k = 2 * BASE_LIMBS (x_{NUM_LIMBS-1}^2), active on slice_m == 0.
  logic [LIMB_BITS-1:0] top_operand;
  logic [PROD_W-1:0]    top_prod;

  assign top_operand = (slice_m == '0) ? limbs_in[NUM_LIMBS - 1] : '0;

  limb_mul_dsp48 #(
      .LIMB_BITS  (LIMB_BITS),
      .REGISTERED (1'b0),
      .PROD_W     (PROD_W)
  ) u_top_mul (
      .clk   (clk),
      .rst_n (rst_n),
      .en    (en),
      .a     (top_operand),
      .b     (top_operand),
      .dbl   (1'b0),
      .prod  (top_prod)
  );

  assign p_top_col = COL_SUM_W'(top_prod);

  // Decompose each column sum P_k into 3 LIMB_W-bit digits (a, b, d) and sum locally.
  logic [WINDOW_LIMBS-1:0][LIMB_W-1:0]   lo_a;
  logic [WINDOW_LIMBS-1:0][LIMB_W-1:0]   lo_b;
  logic [WINDOW_LIMBS-1:0][LIMB_W-1:0]   lo_d;
  logic [WINDOW_LIMBS:0][LIMB_W-1:0]     hi_a;
  logic [WINDOW_LIMBS:0][LIMB_W-1:0]     hi_b;
  logic [WINDOW_LIMBS:0][LIMB_W-1:0]     hi_d;
  logic [REDUCE_LIMBS-1:0][S_LIMB_W-1:0] hi_next;
  logic [WINDOW_LIMBS+1:0][S_LIMB_W-1:0] lo_next;

  always_comb begin
    logic [PADDED_COL_W-1:0] p_pad;

    p_pad = '0;
    for (int u = 0; u < WINDOW_LIMBS; u = u + 1) begin
      p_pad   = PADDED_COL_W'(p_lo_col[u]);
      lo_a[u] = p_pad[LIMB_W - 1 : 0];
      lo_b[u] = p_pad[(2 * LIMB_W) - 1 : LIMB_W];
      lo_d[u] = p_pad[(3 * LIMB_W) - 1 : 2 * LIMB_W];

      p_pad   = PADDED_COL_W'(p_hi_col[u]);
      hi_a[u] = p_pad[LIMB_W - 1 : 0];
      hi_b[u] = p_pad[(2 * LIMB_W) - 1 : LIMB_W];
      hi_d[u] = p_pad[(3 * LIMB_W) - 1 : 2 * LIMB_W];
    end

    p_pad              = PADDED_COL_W'(p_top_col);
    hi_a[WINDOW_LIMBS] = p_pad[LIMB_W - 1 : 0];
    hi_b[WINDOW_LIMBS] = p_pad[(2 * LIMB_W) - 1 : LIMB_W];
    hi_d[WINDOW_LIMBS] = p_pad[(3 * LIMB_W) - 1 : 2 * LIMB_W];

    for (int u = 0; u < (WINDOW_LIMBS + 2); u = u + 1) begin
      lo_next[u] =
          ((u < WINDOW_LIMBS) ? S_LIMB_W'(lo_a[u]) : '0) +
          (((u >= 1) && ((u - 1) < WINDOW_LIMBS)) ? S_LIMB_W'(lo_b[u - 1]) : '0) +
          (((u >= 2) && ((u - 2) < WINDOW_LIMBS)) ? S_LIMB_W'(lo_d[u - 2]) : '0);
    end

    for (int u = 0; u < REDUCE_LIMBS; u = u + 1) begin
      hi_next[u] =
          ((u <= WINDOW_LIMBS) ? S_LIMB_W'(hi_a[u]) : '0) +
          (((u >= 1) && ((u - 1) <= WINDOW_LIMBS)) ? S_LIMB_W'(hi_b[u - 1]) : '0) +
          (((u >= 2) && ((u - 2) <= WINDOW_LIMBS)) ? S_LIMB_W'(hi_d[u - 2]) : '0);
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      d0_q       <= '0;
      hi_limbs_q <= '0;
      lo_limbs_q <= '0;
    end else if (en) begin
      d0_q       <= D0_W'(d0_comb);
      hi_limbs_q <= hi_next;
      lo_limbs_q <= lo_next;
    end
  end

endmodule
