`timescale 1ns/1ps

// Self-locking core clock generator for AWS EC2 F2 Small Shell (XCVU47P).
// On synthesis, derives clk_core (default 200.0 MHz: 100 MHz * 12 / 6) from the
// shell's fixed 100 MHz clk_hbm_ref port using an MMCME4_ADV + BUFG so no runtime
// AWS_CLK_GEN / SDA programming is required on f2.6xlarge.
// In non-SYNTHESIS simulation/lint builds, bypasses directly to clk_bypass.
module cl_core_clk_gen #(
    parameter real CLKIN_PERIOD = 10.000,
    parameter real MMCM_MULT    = 12.000,
    parameter real MMCM_DIV     = 6.000
) (
    input  logic clk_in,
    input  logic clk_bypass,
    input  logic rst_main_n_sync,
    output logic clk_core,
    output logic rst_core_n,
    output logic locked
);

`ifdef SYNTHESIS
  logic clkfb_unbuf;
  logic clkfb_buf;
  logic clk_core_unbuf;
  logic _unused_bypass;
  assign _unused_bypass = clk_bypass;

  MMCME4_ADV #(
      .BANDWIDTH            ("OPTIMIZED"),
      .COMPENSATION         ("AUTO"),
      .STARTUP_WAIT         ("FALSE"),
      .DIVCLK_DIVIDE        (1),
      .CLKFBOUT_MULT_F      (MMCM_MULT),
      .CLKFBOUT_PHASE       (0.000),
      .CLKFBOUT_USE_FINE_PS ("FALSE"),
      .CLKOUT0_DIVIDE_F     (MMCM_DIV),
      .CLKOUT0_PHASE        (0.000),
      .CLKOUT0_DUTY_CYCLE   (0.500),
      .CLKOUT0_USE_FINE_PS  ("FALSE"),
      .CLKIN1_PERIOD        (CLKIN_PERIOD)
  ) u_clk_core_mmcm (
      .CLKFBOUT     (clkfb_unbuf),
      .CLKFBOUTB    (),
      .CLKFBSTOPPED (),
      .CLKINSTOPPED (),
      .CLKOUT0      (clk_core_unbuf),
      .CLKOUT0B     (),
      .CLKOUT1      (),
      .CLKOUT1B     (),
      .CLKOUT2      (),
      .CLKOUT2B     (),
      .CLKOUT3      (),
      .CLKOUT3B     (),
      .CLKOUT4      (),
      .CLKOUT5      (),
      .CLKOUT6      (),
      .DO           (),
      .DRDY         (),
      .LOCKED       (locked),
      .PSDONE       (),
      .CDDCDONE     (),
      .CDDCREQ      (1'b0),
      .CLKFBIN      (clkfb_buf),
      .CLKIN1       (clk_in),
      .CLKIN2       (1'b0),
      .CLKINSEL     (1'b1),
      .DADDR        (7'b0),
      .DCLK         (1'b0),
      .DEN          (1'b0),
      .DI           (16'b0),
      .DWE          (1'b0),
      .PSCLK        (1'b0),
      .PSEN         (1'b0),
      .PSINCDEC     (1'b0),
      .PWRDWN       (1'b0),
      .RST          (1'b0)
  );

  BUFG u_clk_fb_bufg (
      .I (clkfb_unbuf),
      .O (clkfb_buf)
  );

  BUFG u_clk_core_bufg (
      .I (clk_core_unbuf),
      .O (clk_core)
  );
`else
  logic _unused_clk_gen;
  assign _unused_clk_gen = &{1'b0, clk_in, (CLKIN_PERIOD != 0.0), (MMCM_MULT != 0.0), (MMCM_DIV != 0.0)};
  assign clk_core = clk_bypass;
  assign locked   = 1'b1;
`endif

  // Async-assert, sync-deassert reset synchronizer into clk_core domain.
  logic rst_async_n;
  assign rst_async_n = rst_main_n_sync & locked;

  (* async_reg = "true", shreg_extract = "no" *) logic [1:0] rst_core_n_sync_q;
  always_ff @(posedge clk_core or negedge rst_async_n) begin
    if (!rst_async_n) begin
      rst_core_n_sync_q <= 2'b00;
    end else begin
      rst_core_n_sync_q <= {rst_core_n_sync_q[0], 1'b1};
    end
  end

  assign rst_core_n = rst_core_n_sync_q[1];

endmodule
