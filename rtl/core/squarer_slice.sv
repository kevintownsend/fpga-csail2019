`timescale 1ns/1ps
// 4-stage pipelined symmetric column-paired squarer slice.
// Stage 0 (en_s1_pre): local per-tile slice_m_tile_q -> static M-to-1 operand muxes -> DSP AREG/BREG.
// Stage 1 (en_s1_tile_q): DSP48E2 multiply -> PREG.
// Stage 2 (en_s2_tile_q): first stage of pipelined column compressor sums (partial groups).
// Stage 3 (en_s3): final column sums -> local 3-digit sums -> registered H_m / L_m.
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
    input  logic                                    slice_m_load,
    input  logic [SLICE_W-1:0]                      slice_m_next,
    input  logic                                    en_s1_pre,
    input  logic                                    en_s3,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]     limbs_in_slr0,
    input  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]     limbs_in_slr1,
    input  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]     limbs_in_slr2,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [D0_W-1:0]                         d0_q,
    output logic [REDUCE_LIMBS-1:0][S_LIMB_W-1:0]   hi_limbs_q,
    output logic [WINDOW_LIMBS+1:0][S_LIMB_W-1:0]   lo_limbs_q
);

  import csail2019_pkg::*;

  localparam int PROD_W        = (2 * LIMB_BITS) + 1;
  localparam int COL_SUM_W     = (2 * LIMB_BITS) + clog2_safe(NUM_LIMBS);
  localparam int PADDED_COL_W  = (COL_SUM_W > (3 * LIMB_W)) ? COL_SUM_W : (3 * LIMB_W);
  localparam int TILE_SLR0_END = (WINDOW_LIMBS >= 3) ? ((WINDOW_LIMBS + 2) / 3) : 1;
  localparam int TILE_SLR1_END = (WINDOW_LIMBS >= 3) ? (((2 * WINDOW_LIMBS) + 1) / 3) : WINDOW_LIMBS;

  logic [WINDOW_LIMBS-1:0][COL_SUM_W-1:0] p_lo_col;
  logic [WINDOW_LIMBS-1:0][COL_SUM_W-1:0] p_hi_col;
  logic [COL_SUM_W-1:0]                   p_top_col;

  logic [FOLD_FACTOR-1:0][D0_W-1:0]       cand_d0;
  logic [D0_W-1:0]                        d0_s0_q;
  logic [D0_W-1:0]                        d0_s1_q;
  logic [D0_W-1:0]                        d0_s2_q;

  (* equivalent_register_removal = "no" *) logic [SLICE_W-1:0] slice_m_top_q;
  (* equivalent_register_removal = "no" *) logic               en_s1_top_q;
  (* equivalent_register_removal = "no" *) logic               en_s2_top_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      slice_m_top_q <= '0;
      en_s1_top_q   <= 1'b0;
      en_s2_top_q   <= 1'b0;
    end else begin
      if (slice_m_load) begin
        slice_m_top_q <= slice_m_next;
      end
      en_s1_top_q <= en_s1_pre;
      en_s2_top_q <= en_s1_top_q;
    end
  end

  genvar g_m_d0;
  generate
    for (g_m_d0 = 0; g_m_d0 < FOLD_FACTOR; g_m_d0 = g_m_d0 + 1) begin : gen_d0_lut
      localparam int D0_VAL = (FOLD_FACTOR - 1 - g_m_d0) * WINDOW_LIMBS;
      assign cand_d0[g_m_d0] = D0_W'(D0_VAL);
    end
  endgenerate

  always_ff @(posedge clk) begin
    if (en_s1_pre) begin
      d0_s0_q <= cand_d0[slice_m_top_q];
    end
  end

  always_ff @(posedge clk) begin
    if (en_s1_top_q) begin
      d0_s1_q <= d0_s0_q;
    end
  end

  always_ff @(posedge clk) begin
    if (en_s2_top_q) begin
      d0_s2_q <= d0_s1_q;
    end
  end

  // Parity-balanced paired tiles with elaboration-time static M-to-1 operand muxes.
  genvar g_u;
  genvar g_p;
  genvar g_m;
  generate
    for (g_u = 0; g_u < WINDOW_LIMBS; g_u = g_u + 1) begin : gen_tile
      localparam int T_DSPS = tile_dsp_count(BASE_LIMBS, WINDOW_LIMBS, g_u);

      (* equivalent_register_removal = "no" *) logic [SLICE_W-1:0] slice_m_tile_q;
      (* equivalent_register_removal = "no" *) logic               en_s1_tile_q;
      (* equivalent_register_removal = "no" *) logic               en_s2_tile_q;

      logic [T_DSPS-1:0]             is_lo_s0_q;
      logic [T_DSPS-1:0]             is_hi_s0_q;
      logic [T_DSPS-1:0]             is_lo_s1_q;
      logic [T_DSPS-1:0]             is_hi_s1_q;
      logic [T_DSPS-1:0]             is_lo_comb;
      logic [T_DSPS-1:0]             is_hi_comb;
      logic [T_DSPS-1:0][PROD_W-1:0] lo_prods;
      logic [T_DSPS-1:0][PROD_W-1:0] hi_prods;

      always_ff @(posedge clk) begin
        if (!rst_n) begin
          slice_m_tile_q <= '0;
          en_s1_tile_q   <= 1'b0;
          en_s2_tile_q   <= 1'b0;
        end else begin
          if (slice_m_load) begin
            slice_m_tile_q <= slice_m_next;
          end
          en_s1_tile_q <= en_s1_pre;
          en_s2_tile_q <= en_s1_tile_q;
        end
      end

      always_ff @(posedge clk) begin
        if (en_s1_pre) begin
          is_lo_s0_q <= is_lo_comb;
          is_hi_s0_q <= is_hi_comb;
        end
      end

      always_ff @(posedge clk) begin
        if (en_s1_tile_q) begin
          is_lo_s1_q <= is_lo_s0_q;
          is_hi_s1_q <= is_hi_s0_q;
        end
      end

      for (g_p = 0; g_p < T_DSPS; g_p = g_p + 1) begin : gen_mul
        logic [FOLD_FACTOR-1:0][LIMB_BITS-1:0] cand_a;
        logic [FOLD_FACTOR-1:0][LIMB_BITS-1:0] cand_b;
        logic [FOLD_FACTOR-1:0]                cand_dbl;
        logic [FOLD_FACTOR-1:0]                cand_lo;
        logic [FOLD_FACTOR-1:0]                cand_hi;
        logic [LIMB_BITS-1:0]                  mul_a;
        logic [LIMB_BITS-1:0]                  mul_b;
        logic                                  mul_dbl;
        logic [PROD_W-1:0]                     mul_prod;

        for (g_m = 0; g_m < FOLD_FACTOR; g_m = g_m + 1) begin : gen_slice_lut
          localparam int P_I     = tile_pair_idx_i(BASE_LIMBS, WINDOW_LIMBS, FOLD_FACTOR, g_u, g_p, g_m);
          localparam int P_J     = tile_pair_idx_j(BASE_LIMBS, WINDOW_LIMBS, FOLD_FACTOR, g_u, g_p, g_m);
          localparam bit P_IS_LO = tile_pair_is_lo(BASE_LIMBS, WINDOW_LIMBS, FOLD_FACTOR, g_u, g_p, g_m);
          localparam bit P_IS_HI = tile_pair_is_hi(BASE_LIMBS, WINDOW_LIMBS, FOLD_FACTOR, g_u, g_p, g_m);
          localparam bit P_DBL   = tile_pair_dbl(BASE_LIMBS, WINDOW_LIMBS, FOLD_FACTOR, g_u, g_p, g_m);

          if (g_u < TILE_SLR0_END) begin : gen_src_slr0
            assign cand_a[g_m] = (P_IS_LO || P_IS_HI) ? limbs_in_slr0[P_I] : '0;
            assign cand_b[g_m] = (P_IS_LO || P_IS_HI) ? limbs_in_slr0[P_J] : '0;
          end else if (g_u < TILE_SLR1_END) begin : gen_src_slr1
            assign cand_a[g_m] = (P_IS_LO || P_IS_HI) ? limbs_in_slr1[P_I] : '0;
            assign cand_b[g_m] = (P_IS_LO || P_IS_HI) ? limbs_in_slr1[P_J] : '0;
          end else begin : gen_src_slr2
            assign cand_a[g_m] = (P_IS_LO || P_IS_HI) ? limbs_in_slr2[P_I] : '0;
            assign cand_b[g_m] = (P_IS_LO || P_IS_HI) ? limbs_in_slr2[P_J] : '0;
          end
          assign cand_dbl[g_m] = P_DBL;
          assign cand_lo[g_m]  = P_IS_LO;
          assign cand_hi[g_m]  = P_IS_HI;
        end

        assign mul_a           = cand_a[slice_m_tile_q];
        assign mul_b           = cand_b[slice_m_tile_q];
        assign mul_dbl         = cand_dbl[slice_m_tile_q];
        assign is_lo_comb[g_p] = cand_lo[slice_m_tile_q];
        assign is_hi_comb[g_p] = cand_hi[slice_m_tile_q];

        limb_mul_dsp48 #(
            .LIMB_BITS  (LIMB_BITS),
            .REGISTERED (1'b1),
            .PROD_W     (PROD_W)
        ) u_mul (
            .clk   (clk),
            .rst_n (rst_n),
            .en    (en_s1_tile_q),
            .a     (mul_a),
            .b     (mul_b),
            .dbl   (mul_dbl),
            .prod  (mul_prod)
        );

        assign lo_prods[g_p] = is_lo_s1_q[g_p] ? mul_prod : '0;
        assign hi_prods[g_p] = is_hi_s1_q[g_p] ? mul_prod : '0;
      end

      col_compressor #(
          .NUM_INPUTS (T_DSPS),
          .IN_W       (PROD_W),
          .OUT_W      (COL_SUM_W),
          .PIPELINED  (1'b1),
          .NUM_GROUPS (8)
      ) u_lo_sum (
          .clk     (clk),
          .rst_n   (rst_n),
          .en      (en_s2_tile_q),
          .in_vals (lo_prods),
          .sum_out (p_lo_col[g_u])
      );

      col_compressor #(
          .NUM_INPUTS (T_DSPS),
          .IN_W       (PROD_W),
          .OUT_W      (COL_SUM_W),
          .PIPELINED  (1'b1),
          .NUM_GROUPS (8)
      ) u_hi_sum (
          .clk     (clk),
          .rst_n   (rst_n),
          .en      (en_s2_tile_q),
          .in_vals (hi_prods),
          .sum_out (p_hi_col[g_u])
      );
    end
  endgenerate

  // Top-most column k = 2 * BASE_LIMBS (x_{NUM_LIMBS-1}^2), active on slice_m_top_q == 0.
  logic [LIMB_BITS-1:0] top_operand;
  logic [PROD_W-1:0]    top_prod;
  logic [PROD_W-1:0]    top_prod_s2_q;

  assign top_operand = (slice_m_top_q == '0) ? limbs_in_slr2[NUM_LIMBS - 1] : '0;

  limb_mul_dsp48 #(
      .LIMB_BITS  (LIMB_BITS),
      .REGISTERED (1'b1),
      .PROD_W     (PROD_W)
  ) u_top_mul (
      .clk   (clk),
      .rst_n (rst_n),
      .en    (en_s1_top_q),
      .a     (top_operand),
      .b     (top_operand),
      .dbl   (1'b0),
      .prod  (top_prod)
  );

  always_ff @(posedge clk) begin
    if (en_s2_top_q) begin
      top_prod_s2_q <= top_prod;
    end
  end

  assign p_top_col = COL_SUM_W'(top_prod_s2_q);

  // Stage 3: Decompose each column sum P_k into 3 LIMB_W-bit digits (a, b, d) and sum locally.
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

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      d0_q       <= '0;
      hi_limbs_q <= '0;
      lo_limbs_q <= '0;
    end else if (en_s3) begin
      d0_q       <= d0_s2_q;
      hi_limbs_q <= hi_next;
      lo_limbs_q <= lo_next;
    end
  end

endmodule
