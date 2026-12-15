`timescale 1ns/1ps
// Parameterized combinational column adder (compressor).
module col_compressor #(
    parameter int NUM_INPUTS = 16,
    parameter int IN_W       = 18,
    parameter int OUT_W      = 22
) (
    input  logic [NUM_INPUTS-1:0][IN_W-1:0] in_vals,
    output logic [OUT_W-1:0]                sum_out
);

  always_comb begin
    sum_out = '0;
    for (int i = 0; i < NUM_INPUTS; i = i + 1) begin
      sum_out = sum_out + OUT_W'(in_vals[i]);
    end
  end

endmodule
