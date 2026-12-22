`timescale 1ns/1ps
// 6-stage pipelined symmetric column-paired squarer slice.
// Stage 0 (slice_m_slr*_q + always-enabled AREG/BREG + is_lo/hi_s0_q): per-SLR hub -> M-to-1 muxes (pre-shifted P_DBL).
// Stage 1 (en_s1_slr*_q): DSP48E2 multiply -> PREG (plus is_lo/hi_s1_q).
// Stage 2 (en_s2_slr*_q): first stage of 2-stage pipelined column compressor sums (16 groups).
// Stage 3 (en_s3_slr*_q): second stage of 2-stage pipelined column compressor sums (4 groups).
// Stage 4 (unconditional, tile-local): final column sums registered inside each tile's own SLR.
// Stage 5 (unconditional, SLR1-hub): local 3-digit sums -> registered H_m / L_m / d0 in SLR1.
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
    input  logic                                    rst_n_slr0,
    input  logic                                    rst_n_slr1,
    input  logic                                    rst_n_slr2,
    input  logic                                    slice_m_load,
    input  logic [SLICE_W-1:0]                      slice_m_next,
    input  logic                                    en_s1_pre,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]     limbs_in_slr0,
    input  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]     limbs_in_slr1,
    input  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]     limbs_in_slr2,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [D0_W-1:0]                         d0_slr1_q,
    output logic [REDUCE_LIMBS-1:0][S_LIMB_W-1:0]   hi_limbs_slr1_q,
    output logic [WINDOW_LIMBS+1:0][S_LIMB_W-1:0]   lo_limbs_slr1_q
);

  import csail2019_pkg::*;

  localparam int PROD_W        = (2 * LIMB_BITS) + 1;
  localparam int COL_SUM_W     = (2 * LIMB_BITS) + clog2_safe(NUM_LIMBS);
  localparam int PADDED_COL_W  = (COL_SUM_W > (3 * LIMB_W)) ? COL_SUM_W : (3 * LIMB_W);
  localparam int TILE_SLR0_END = (WINDOW_LIMBS >= 3) ? ((WINDOW_LIMBS + 2) / 3) : 1;
  localparam int TILE_SLR1_END = (WINDOW_LIMBS >= 3) ? (((2 * WINDOW_LIMBS) + 1) / 3) : WINDOW_LIMBS;

  logic [WINDOW_LIMBS-1:0][COL_SUM_W-1:0] p_lo_col;
  logic [WINDOW_LIMBS-1:0][COL_SUM_W-1:0] p_hi_col;
  logic [COL_SUM_W-1:0]                   p_top_col_q;

  logic [FOLD_FACTOR-1:0][D0_W-1:0]       cand_d0;
  logic [D0_W-1:0]                        d0_s0_q;
  logic [D0_W-1:0]                        d0_s1_q;
  logic [D0_W-1:0]                        d0_s2_q;
  logic [D0_W-1:0]                        d0_s3_q;
  logic [D0_W-1:0]                        d0_s4_q;

  // Tiny per-SLR hub registers (fo = 9 total on slice_m_load/slice_m_next) feeding
  // max_fanout-replicated unconditional resetless slice_m_slr{0,1,2}_q registers (zero CE).
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [SLICE_W-1:0] slice_m_pre_slr0_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [SLICE_W-1:0] slice_m_pre_slr1_q;
  (* equivalent_register_removal = "no", dont_touch = "true" *) logic [SLICE_W-1:0] slice_m_pre_slr2_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic [SLICE_W-1:0] slice_m_slr0_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic [SLICE_W-1:0] slice_m_slr1_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic [SLICE_W-1:0] slice_m_slr2_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic en_s1_slr0_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic en_s1_slr1_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic en_s1_slr2_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic en_s2_slr0_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic en_s2_slr1_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic en_s2_slr2_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic en_s3_slr0_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic en_s3_slr1_q;
  (* equivalent_register_removal = "no", max_fanout = 128 *) logic en_s3_slr2_q;

  always_ff @(posedge clk) begin
    if (!rst_n_slr0) begin
      slice_m_pre_slr0_q <= '0;
      en_s1_slr0_q       <= 1'b0;
      en_s2_slr0_q       <= 1'b0;
      en_s3_slr0_q       <= 1'b0;
    end else begin
      if (slice_m_load) begin
        slice_m_pre_slr0_q <= slice_m_next;
      end
      en_s1_slr0_q <= en_s1_pre;
      en_s2_slr0_q <= en_s1_slr0_q;
      en_s3_slr0_q <= en_s2_slr0_q;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n_slr1) begin
      slice_m_pre_slr1_q <= '0;
      en_s1_slr1_q       <= 1'b0;
      en_s2_slr1_q       <= 1'b0;
      en_s3_slr1_q       <= 1'b0;
    end else begin
      if (slice_m_load) begin
        slice_m_pre_slr1_q <= slice_m_next;
      end
      en_s1_slr1_q <= en_s1_pre;
      en_s2_slr1_q <= en_s1_slr1_q;
      en_s3_slr1_q <= en_s2_slr1_q;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n_slr2) begin
      slice_m_pre_slr2_q <= '0;
      en_s1_slr2_q       <= 1'b0;
      en_s2_slr2_q       <= 1'b0;
      en_s3_slr2_q       <= 1'b0;
    end else begin
      if (slice_m_load) begin
        slice_m_pre_slr2_q <= slice_m_next;
      end
      en_s1_slr2_q <= en_s1_pre;
      en_s2_slr2_q <= en_s1_slr2_q;
      en_s3_slr2_q <= en_s2_slr2_q;
    end
  end

  genvar g_m_d0;
  generate
    for (g_m_d0 = 0; g_m_d0 < FOLD_FACTOR; g_m_d0 = g_m_d0 + 1) begin : gen_d0_lut
      localparam int D0_VAL = (FOLD_FACTOR - 1 - g_m_d0) * WINDOW_LIMBS;
      assign cand_d0[g_m_d0] = D0_W'(D0_VAL);
    end
  endgenerate

  // Shared unconditional resetless per-SLR slice_m copies + d0 pipeline (SLR2).
  always_ff @(posedge clk) begin
    slice_m_slr0_q <= slice_m_pre_slr0_q;
    slice_m_slr1_q <= slice_m_pre_slr1_q;
    slice_m_slr2_q <= slice_m_pre_slr2_q;
    d0_s0_q        <= cand_d0[slice_m_slr2_q];
    d0_s4_q        <= d0_s3_q;
  end

  always_ff @(posedge clk) begin
    if (en_s1_slr2_q) begin
      d0_s1_q <= d0_s0_q;
    end
  end

  always_ff @(posedge clk) begin
    if (en_s2_slr2_q) begin
      d0_s2_q <= d0_s1_q;
    end
  end

  always_ff @(posedge clk) begin
    if (en_s3_slr2_q) begin
      d0_s3_q <= d0_s2_q;
    end
  end

  // Parity-balanced paired tiles with elaboration-time static M-to-1 operand muxes.
  genvar g_u;
  genvar g_p;
  genvar g_m;
  generate
    for (g_u = 0; g_u < WINDOW_LIMBS; g_u = g_u + 1) begin : gen_tile
      localparam int T_DSPS = tile_dsp_count(BASE_LIMBS, WINDOW_LIMBS, g_u);

      logic                          tile_rst_n;
      logic [SLICE_W-1:0]            tile_slice_m;
      logic                          tile_en_s1;
      logic                          tile_en_s2;
      logic                          tile_en_s3;
      logic [T_DSPS-1:0]             is_lo_s0_q;
      logic [T_DSPS-1:0]             is_hi_s0_q;
      logic [T_DSPS-1:0]             is_lo_s1_q;
      logic [T_DSPS-1:0]             is_hi_s1_q;
      logic [T_DSPS-1:0]             is_lo_comb;
      logic [T_DSPS-1:0]             is_hi_comb;
      logic [T_DSPS-1:0][PROD_W-1:0] lo_prods;
      logic [T_DSPS-1:0][PROD_W-1:0] hi_prods;
      logic [COL_SUM_W-1:0]          p_lo_col_comb;
      logic [COL_SUM_W-1:0]          p_hi_col_comb;
      logic [COL_SUM_W-1:0]          p_lo_col_q;
      logic [COL_SUM_W-1:0]          p_hi_col_q;

      if (g_u < TILE_SLR0_END) begin : gen_ctrl_slr0
        assign tile_rst_n   = rst_n_slr0;
        assign tile_slice_m = slice_m_slr0_q;
        assign tile_en_s1   = en_s1_slr0_q;
        assign tile_en_s2   = en_s2_slr0_q;
        assign tile_en_s3   = en_s3_slr0_q;
      end else if (g_u < TILE_SLR1_END) begin : gen_ctrl_slr1
        assign tile_rst_n   = rst_n_slr1;
        assign tile_slice_m = slice_m_slr1_q;
        assign tile_en_s1   = en_s1_slr1_q;
        assign tile_en_s2   = en_s2_slr1_q;
        assign tile_en_s3   = en_s3_slr1_q;
      end else begin : gen_ctrl_slr2
        assign tile_rst_n   = rst_n_slr2;
        assign tile_slice_m = slice_m_slr2_q;
        assign tile_en_s1   = en_s1_slr2_q;
        assign tile_en_s2   = en_s2_slr2_q;
        assign tile_en_s3   = en_s3_slr2_q;
      end

      // Unconditional resetless Stage 0 capture (matches DSP AREG/BREG).
      always_ff @(posedge clk) begin
        is_lo_s0_q <= is_lo_comb;
        is_hi_s0_q <= is_hi_comb;
      end

      always_ff @(posedge clk) begin
        if (tile_en_s1) begin
          is_lo_s1_q <= is_lo_s0_q;
          is_hi_s1_q <= is_hi_s0_q;
        end
      end

      for (g_p = 0; g_p < T_DSPS; g_p = g_p + 1) begin : gen_mul
        logic [FOLD_FACTOR-1:0][LIMB_BITS:0]   cand_a_scaled;
        logic [FOLD_FACTOR-1:0][LIMB_BITS-1:0] cand_b;
        logic [FOLD_FACTOR-1:0]                cand_lo;
        logic [FOLD_FACTOR-1:0]                cand_hi;
        logic [LIMB_BITS:0]                    mul_a_scaled;
        logic [LIMB_BITS-1:0]                  mul_b;
        logic [PROD_W-1:0]                     mul_prod;

        for (g_m = 0; g_m < FOLD_FACTOR; g_m = g_m + 1) begin : gen_slice_lut
          localparam int P_I     = tile_pair_idx_i(BASE_LIMBS, WINDOW_LIMBS, FOLD_FACTOR, g_u, g_p, g_m);
          localparam int P_J     = tile_pair_idx_j(BASE_LIMBS, WINDOW_LIMBS, FOLD_FACTOR, g_u, g_p, g_m);
          localparam bit P_IS_LO = tile_pair_is_lo(BASE_LIMBS, WINDOW_LIMBS, FOLD_FACTOR, g_u, g_p, g_m);
          localparam bit P_IS_HI = tile_pair_is_hi(BASE_LIMBS, WINDOW_LIMBS, FOLD_FACTOR, g_u, g_p, g_m);
          localparam bit P_DBL   = tile_pair_dbl(BASE_LIMBS, WINDOW_LIMBS, FOLD_FACTOR, g_u, g_p, g_m);

          if (g_u < TILE_SLR0_END) begin : gen_src_slr0
            assign cand_a_scaled[g_m] = (P_IS_LO || P_IS_HI) ?
                (P_DBL ? {limbs_in_slr0[P_I], 1'b0} : {1'b0, limbs_in_slr0[P_I]}) : '0;
            assign cand_b[g_m] = (P_IS_LO || P_IS_HI) ? limbs_in_slr0[P_J] : '0;
          end else if (g_u < TILE_SLR1_END) begin : gen_src_slr1
            assign cand_a_scaled[g_m] = (P_IS_LO || P_IS_HI) ?
                (P_DBL ? {limbs_in_slr1[P_I], 1'b0} : {1'b0, limbs_in_slr1[P_I]}) : '0;
            assign cand_b[g_m] = (P_IS_LO || P_IS_HI) ? limbs_in_slr1[P_J] : '0;
          end else begin : gen_src_slr2
            assign cand_a_scaled[g_m] = (P_IS_LO || P_IS_HI) ?
                (P_DBL ? {limbs_in_slr2[P_I], 1'b0} : {1'b0, limbs_in_slr2[P_I]}) : '0;
            assign cand_b[g_m] = (P_IS_LO || P_IS_HI) ? limbs_in_slr2[P_J] : '0;
          end
          assign cand_lo[g_m]  = P_IS_LO;
          assign cand_hi[g_m]  = P_IS_HI;
        end

        assign mul_a_scaled    = cand_a_scaled[tile_slice_m];
        assign mul_b           = cand_b[tile_slice_m];
        assign is_lo_comb[g_p] = cand_lo[tile_slice_m];
        assign is_hi_comb[g_p] = cand_hi[tile_slice_m];

        limb_mul_dsp48 #(
            .LIMB_BITS   (LIMB_BITS),
            .REGISTERED  (1'b1),
            .PROD_W      (PROD_W),
            .PRESCALED_A (1'b1)
        ) u_mul (
            .clk   (clk),
            .rst_n (tile_rst_n),
            .en    (tile_en_s1),
            .a     (mul_a_scaled),
            .b     (mul_b),
            .dbl   (1'b0),
            .prod  (mul_prod)
        );

        assign lo_prods[g_p] = is_lo_s1_q[g_p] ? mul_prod : '0;
        assign hi_prods[g_p] = is_hi_s1_q[g_p] ? mul_prod : '0;
      end

      col_compressor #(
          .NUM_INPUTS    (T_DSPS),
          .IN_W          (PROD_W),
          .OUT_W         (COL_SUM_W),
          .PIPELINED     (1'b1),
          .NUM_GROUPS    (16),
          .PIPE_STAGES   (2),
          .NUM_GROUPS_S2 (4)
      ) u_lo_sum (
          .clk     (clk),
          .rst_n   (tile_rst_n),
          .en      (tile_en_s2),
          .en_s2   (tile_en_s3),
          .in_vals (lo_prods),
          .sum_out (p_lo_col_comb)
      );

      col_compressor #(
          .NUM_INPUTS    (T_DSPS),
          .IN_W          (PROD_W),
          .OUT_W         (COL_SUM_W),
          .PIPELINED     (1'b1),
          .NUM_GROUPS    (16),
          .PIPE_STAGES   (2),
          .NUM_GROUPS_S2 (4)
      ) u_hi_sum (
          .clk     (clk),
          .rst_n   (tile_rst_n),
          .en      (tile_en_s2),
          .en_s2   (tile_en_s3),
          .in_vals (hi_prods),
          .sum_out (p_hi_col_comb)
      );

      // Stage 4: Unconditional resetless tile-local register (zero SLR crossing, zero CE).
      always_ff @(posedge clk) begin
        p_lo_col_q <= p_lo_col_comb;
        p_hi_col_q <= p_hi_col_comb;
      end

      assign p_lo_col[g_u] = p_lo_col_q;
      assign p_hi_col[g_u] = p_hi_col_q;
    end
  endgenerate

  // Top-most column k = 2 * BASE_LIMBS (x_{NUM_LIMBS-1}^2), active on slice_m_slr2_q == 0.
  logic [LIMB_BITS-1:0] top_operand;
  logic [PROD_W-1:0]    top_prod;
  logic [PROD_W-1:0]    top_prod_s2_q;
  logic [PROD_W-1:0]    top_prod_s3_q;

  assign top_operand = (slice_m_slr2_q == '0) ? limbs_in_slr2[NUM_LIMBS - 1] : '0;

  limb_mul_dsp48 #(
      .LIMB_BITS  (LIMB_BITS),
      .REGISTERED (1'b1),
      .PROD_W     (PROD_W)
  ) u_top_mul (
      .clk   (clk),
      .rst_n (rst_n_slr2),
      .en    (en_s1_slr2_q),
      .a     (top_operand),
      .b     (top_operand),
      .dbl   (1'b0),
      .prod  (top_prod)
  );

  always_ff @(posedge clk) begin
    if (en_s2_slr2_q) begin
      top_prod_s2_q <= top_prod;
    end
    if (en_s3_slr2_q) begin
      top_prod_s3_q <= top_prod_s2_q;
    end
  end

  always_ff @(posedge clk) begin
    p_top_col_q <= COL_SUM_W'(top_prod_s3_q);
  end

  // Stage 5: Decompose each registered column sum P_k into 3 LIMB_W-bit digits and sum into SLR1 hub.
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

    p_pad              = PADDED_COL_W'(p_top_col_q);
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

  // Unconditional resetless SLR1-hub outputs (max 1 hop from any SLR, zero CE/rst).
  always_ff @(posedge clk) begin
    d0_slr1_q       <= d0_s4_q;
    hi_limbs_slr1_q <= hi_next;
    lo_limbs_slr1_q <= lo_next;
  end

endmodule
