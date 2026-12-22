`timescale 1ns/1ps
// Unsigned redundant-limb multiplier targeting a single AMD DSP48E2 (27x18 signed).
// Computes prod = (dbl ? 2 : 1) * a * b by shifting operand a by 1 bit when dbl=1.
module limb_mul_dsp48 #(
    parameter int LIMB_BITS   = 17,
    parameter bit REGISTERED  = 1'b0,
    parameter int PROD_W      = (2 * LIMB_BITS) + 1,
    parameter bit PRESCALED_A = 1'b0,
    parameter int A_W         = PRESCALED_A ? (LIMB_BITS + 1) : LIMB_BITS
) (
    input  logic                 clk,
    input  logic                 rst_n,
    input  logic                 en,
    input  logic [A_W-1:0]       a,
    input  logic [LIMB_BITS-1:0] b,
    input  logic                 dbl,
    output logic [PROD_W-1:0]    prod
);

  // Use 18-bit unsigned left factor (<= 26-bit unsigned range of DSP48E2 A port)
  // and 17-bit unsigned right factor (fits 18-bit signed DSP48E2 B port with MSB=0).
  logic [LIMB_BITS:0] a_scaled;
  generate
    if (PRESCALED_A) begin : gen_prescaled
      logic _unused_dbl;
      assign _unused_dbl = &{1'b0, dbl};
      assign a_scaled    = a;
    end else begin : gen_dyn_scale
      assign a_scaled = dbl ? {a, 1'b0} : {1'b0, a};
    end
  endgenerate

  generate
    if (REGISTERED) begin : gen_reg
      logic _unused_rst;
      assign _unused_rst = &{1'b0, rst_n};

      logic [LIMB_BITS:0]   a_reg;
      logic [LIMB_BITS-1:0] b_reg;
      (* use_dsp = "yes" *) logic [PROD_W-1:0] mul_reg_comb;

      always_ff @(posedge clk) begin
        a_reg <= a_scaled;
        b_reg <= b;
      end

      always_comb begin
        mul_reg_comb = PROD_W'(a_reg) * PROD_W'(b_reg);
      end

      always_ff @(posedge clk) begin
        if (en) begin
          prod <= mul_reg_comb;
        end
      end
    end else begin : gen_comb
      // Keep clk/rst_n/en referenced cleanly when REGISTERED == 0.
      logic _unused_ok;
      assign _unused_ok = &{1'b0, clk, rst_n, en};

      (* use_dsp = "yes" *) logic [PROD_W-1:0] mul_comb;

      always_comb begin
        mul_comb = PROD_W'(a_scaled) * PROD_W'(b);
      end

      assign prod = mul_comb;
    end
  endgenerate

endmodule
