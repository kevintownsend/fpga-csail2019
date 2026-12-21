`timescale 1ns/1ps
// Parameterized column adder (compressor) with optional 2-stage synchronous pipeline.
// When PIPELINED == 1, splits NUM_INPUTS into NUM_GROUPS balanced partial sums registered
// on `en` before a shallow final Stage 2 sum.
module col_compressor #(
    parameter int NUM_INPUTS = 16,
    parameter int IN_W       = 18,
    parameter int OUT_W      = 22,
    parameter bit PIPELINED  = 1'b0,
    parameter int NUM_GROUPS = 4
) (
    input  logic                            clk,
    input  logic                            rst_n,
    input  logic                            en,
    input  logic [NUM_INPUTS-1:0][IN_W-1:0] in_vals,
    output logic [OUT_W-1:0]                sum_out
);

  import csail2019_pkg::clog2_safe;

  generate
    if (!PIPELINED) begin : gen_comb
      logic _unused_ok;
      assign _unused_ok = &{1'b0, clk, rst_n, en};

      always_comb begin
        sum_out = '0;
        for (int i = 0; i < NUM_INPUTS; i = i + 1) begin
          sum_out = sum_out + OUT_W'(in_vals[i]);
        end
      end
    end else begin : gen_pipe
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
      assign _unused_rst = &{1'b0, rst_n};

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
    end
  endgenerate

endmodule
