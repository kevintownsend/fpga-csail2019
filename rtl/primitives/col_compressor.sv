`timescale 1ns/1ps
// Parameterized column adder (compressor) with optional 1- or 2-stage synchronous pipeline.
// PIPE_STAGES == 0: combinational.
// PIPE_STAGES == 1: splits NUM_INPUTS into NUM_GROUPS registered on `en`, then comb final sum.
// PIPE_STAGES == 2: splits NUM_INPUTS -> NUM_GROUPS -> NUM_GROUPS_S2, then comb final sum. Both stages are
//   free-running (no CE): sum_out follows in_vals by exactly 2 cycles, so callers must sample it on a fixed
//   schedule and not rely on it holding. `en`/`en_s2` are unused here; gating thousands of CE pins was the
//   largest source of failing 200 MHz paths in Run 12.
module col_compressor #(
    parameter int NUM_INPUTS    = 16,
    parameter int IN_W          = 18,
    parameter int OUT_W         = 22,
    parameter bit PIPELINED     = 1'b0,
    parameter int NUM_GROUPS    = 4,
    parameter int PIPE_STAGES   = (PIPELINED ? 1 : 0),
    parameter int NUM_GROUPS_S2 = 4
) (
    input  logic                            clk,
    input  logic                            rst_n,
    input  logic                            en,
    input  logic                            en_s2,
    input  logic [NUM_INPUTS-1:0][IN_W-1:0] in_vals,
    output logic [OUT_W-1:0]                sum_out
);

  import csail2019_pkg::clog2_safe;

  generate
    if (PIPE_STAGES == 0) begin : gen_comb
      logic _unused_ok;
      assign _unused_ok = &{1'b0, clk, rst_n, en, en_s2};

      always_comb begin
        sum_out = '0;
        for (int i = 0; i < NUM_INPUTS; i = i + 1) begin
          sum_out = sum_out + OUT_W'(in_vals[i]);
        end
      end
    end else if (PIPE_STAGES == 1) begin : gen_pipe
      localparam int EFF_GROUPS = (NUM_GROUPS < 1) ? 1 :
                                  ((NUM_GROUPS > NUM_INPUTS) ? NUM_INPUTS : NUM_GROUPS);
      localparam int GRP_SIZE   = (NUM_INPUTS + EFF_GROUPS - 1) / EFF_GROUPS;
      localparam int RAW_GRP_W  = IN_W + clog2_safe(GRP_SIZE);
      localparam int GRP_W      = (RAW_GRP_W < OUT_W) ? RAW_GRP_W : OUT_W;

      logic [EFF_GROUPS-1:0][GRP_W-1:0] grp_sum_comb;
      logic [EFF_GROUPS-1:0][GRP_W-1:0] grp_sum_q;

      genvar g_grp;
      for (g_grp = 0; g_grp < EFF_GROUPS; g_grp = g_grp + 1) begin : gen_grp
        localparam int G_START = g_grp * GRP_SIZE;
        localparam int G_END   = (((g_grp + 1) * GRP_SIZE) < NUM_INPUTS) ?
                                 ((g_grp + 1) * GRP_SIZE) : NUM_INPUTS;

        always_comb begin
          grp_sum_comb[g_grp] = '0;
          for (int i = G_START; i < G_END; i = i + 1) begin
            grp_sum_comb[g_grp] = grp_sum_comb[g_grp] + GRP_W'(in_vals[i]);
          end
        end
      end

      logic _unused_rst;
      assign _unused_rst = &{1'b0, rst_n, en_s2};

      always_ff @(posedge clk) begin
        if (en) begin
          grp_sum_q <= grp_sum_comb;
        end
      end

      always_comb begin
        sum_out = '0;
        for (int g = 0; g < EFF_GROUPS; g = g + 1) begin
          sum_out = sum_out + OUT_W'(grp_sum_q[g]);
        end
      end
    end else begin : gen_pipe2
      localparam int EFF_G1   = (NUM_GROUPS < 1) ? 1 :
                                ((NUM_GROUPS > NUM_INPUTS) ? NUM_INPUTS : NUM_GROUPS);
      localparam int G1_SIZE  = (NUM_INPUTS + EFF_G1 - 1) / EFF_G1;
      localparam int RAW_G1_W = IN_W + clog2_safe(G1_SIZE);
      localparam int G1_W     = (RAW_G1_W < OUT_W) ? RAW_G1_W : OUT_W;

      localparam int EFF_G2   = (NUM_GROUPS_S2 < 1) ? 1 :
                                ((NUM_GROUPS_S2 > EFF_G1) ? EFF_G1 : NUM_GROUPS_S2);
      localparam int G2_SIZE  = (EFF_G1 + EFF_G2 - 1) / EFF_G2;
      localparam int RAW_G2_W = G1_W + clog2_safe(G2_SIZE);
      localparam int G2_W     = (RAW_G2_W < OUT_W) ? RAW_G2_W : OUT_W;

      logic [EFF_G1-1:0][G1_W-1:0] grp1_sum_comb;
      logic [EFF_G1-1:0][G1_W-1:0] grp1_sum_q;
      logic [EFF_G2-1:0][G2_W-1:0] grp2_sum_comb;
      logic [EFF_G2-1:0][G2_W-1:0] grp2_sum_q;

      genvar g_1;
      for (g_1 = 0; g_1 < EFF_G1; g_1 = g_1 + 1) begin : gen_g1
        localparam int G1_START = g_1 * G1_SIZE;
        localparam int G1_END   = (((g_1 + 1) * G1_SIZE) < NUM_INPUTS) ?
                                  ((g_1 + 1) * G1_SIZE) : NUM_INPUTS;

        always_comb begin
          grp1_sum_comb[g_1] = '0;
          for (int i = G1_START; i < G1_END; i = i + 1) begin
            grp1_sum_comb[g_1] = grp1_sum_comb[g_1] + G1_W'(in_vals[i]);
          end
        end
      end

      genvar g_2;
      for (g_2 = 0; g_2 < EFF_G2; g_2 = g_2 + 1) begin : gen_g2
        localparam int G2_START = g_2 * G2_SIZE;
        localparam int G2_END   = (((g_2 + 1) * G2_SIZE) < EFF_G1) ?
                                  ((g_2 + 1) * G2_SIZE) : EFF_G1;

        always_comb begin
          grp2_sum_comb[g_2] = '0;
          for (int i = G2_START; i < G2_END; i = i + 1) begin
            grp2_sum_comb[g_2] = grp2_sum_comb[g_2] + G2_W'(grp1_sum_q[i]);
          end
        end
      end

      logic _unused_ctrl;
      assign _unused_ctrl = &{1'b0, rst_n, en, en_s2};

      always_ff @(posedge clk) begin
        grp1_sum_q <= grp1_sum_comb;
        grp2_sum_q <= grp2_sum_comb;
      end

      always_comb begin
        sum_out = '0;
        for (int g = 0; g < EFF_G2; g = g + 1) begin
          sum_out = sum_out + OUT_W'(grp2_sum_q[g]);
        end
      end
    end
  endgenerate

endmodule
