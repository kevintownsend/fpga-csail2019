`timescale 1ns/1ps
// Single-clock True Dual-Port RAM slice following AMD UG901 UltraRAM / BRAM template
// with hard output pipeline register (OREG_A/B on URAM288, DOA/DOB_REG on RAMB36E2).
module tdp_ram_slice #(
    parameter int DATA_W    = 72,
    parameter int DEPTH     = 2048,
    parameter int ADDR_W    = 11,
    parameter bit USE_ULTRA = 1'b1
) (
    input  logic              clk,
    // Port A (write + read)
    input  logic              ena,
    input  logic              wea,
    input  logic [ADDR_W-1:0] addra,
    input  logic [DATA_W-1:0] dina,
    input  logic              regcea,
    output logic [DATA_W-1:0] douta,
    // Port B (read-only)
    input  logic              enb,
    input  logic [ADDR_W-1:0] addrb,
    input  logic              regceb,
    output logic [DATA_W-1:0] doutb
);

  generate
    if (USE_ULTRA) begin : gen_ultra
      (* ram_style = "ultra" *)
      logic [DATA_W-1:0] mem [0:DEPTH-1];
      logic [DATA_W-1:0] mem_reg_a;
      logic [DATA_W-1:0] mem_reg_b;

      always_ff @(posedge clk) begin
        if (ena) begin
          if (wea) begin
            mem[addra] <= dina;
          end else begin
            mem_reg_a <= mem[addra];
          end
        end
      end

      always_ff @(posedge clk) begin
        if (regcea) begin
          douta <= mem_reg_a;
        end
      end

      always_ff @(posedge clk) begin
        if (enb) begin
          mem_reg_b <= mem[addrb];
        end
      end

      always_ff @(posedge clk) begin
        if (regceb) begin
          doutb <= mem_reg_b;
        end
      end
    end else begin : gen_block
      (* ram_style = "block" *)
      logic [DATA_W-1:0] mem [0:DEPTH-1];
      logic [DATA_W-1:0] mem_reg_a;
      logic [DATA_W-1:0] mem_reg_b;

      always_ff @(posedge clk) begin
        if (ena) begin
          if (wea) begin
            mem[addra] <= dina;
          end else begin
            mem_reg_a <= mem[addra];
          end
        end
      end

      always_ff @(posedge clk) begin
        if (regcea) begin
          douta <= mem_reg_a;
        end
      end

      always_ff @(posedge clk) begin
        if (enb) begin
          mem_reg_b <= mem[addrb];
        end
      end

      always_ff @(posedge clk) begin
        if (regceb) begin
          doutb <= mem_reg_b;
        end
      end
    end
  endgenerate

endmodule
