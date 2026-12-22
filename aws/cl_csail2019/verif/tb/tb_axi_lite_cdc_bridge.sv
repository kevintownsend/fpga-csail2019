`timescale 1ns/1ps

// Self-checking async-clock testbench for axi_lite_cdc_bridge + csail2019_ocl_top.
// Drives s_clk at 250 MHz (4.0 ns period) and m_clk at 200 MHz (5.0 ns period).
module tb_axi_lite_cdc_bridge;

  import csail2019_pkg::*;

  localparam int MOD_BITS        = 128;
  localparam int LIMB_W          = 16;
  localparam int REDUNDANT_BITS  = 1;
  localparam int FOLD_FACTOR     = 4;
  localparam int TABLE_CHUNK_W   = 8;
  localparam int READ_PHASES     = 1;
  localparam bit TABLE_ROM_MODE  = 1'b0;

  localparam int BASE_LIMBS      = MOD_BITS / LIMB_W;
  localparam int NUM_LIMBS       = BASE_LIMBS + 1;
  localparam int LIMB_BITS       = LIMB_W + REDUNDANT_BITS;
  localparam int WINDOW_LIMBS    = BASE_LIMBS / FOLD_FACTOR;
  localparam int REDUCE_LIMBS    = WINDOW_LIMBS + 3;
  localparam int NUM_CHUNKS      = num_chunks_for_limb(LIMB_BITS, TABLE_CHUNK_W);
  localparam int NUM_TABLES      = REDUCE_LIMBS * NUM_CHUNKS;
  localparam int WORDS_PER_ENTRY = (MOD_BITS + 31) / 32;
  localparam int CYC_PER_ITER    = FOLD_FACTOR * (READ_PHASES + 7) + 8;

  // Register offsets
  localparam logic [31:0] REG_CTRL           = 32'h0000;
  localparam logic [31:0] REG_STATUS         = 32'h0004;
  localparam logic [31:0] REG_BUILD_ID       = 32'h0008;
  localparam logic [31:0] REG_CLK_CFG        = 32'h000C;
  localparam logic [31:0] REG_TARGET_ITER_LO = 32'h0010;
  localparam logic [31:0] REG_TARGET_ITER_HI = 32'h0014;
  localparam logic [31:0] REG_CURR_ITER_LO   = 32'h0018;
  localparam logic [31:0] REG_CURR_ITER_HI   = 32'h001C;
  localparam logic [31:0] REG_CHKPT_INT_LO   = 32'h0020;
  localparam logic [31:0] REG_CHKPT_INT_HI   = 32'h0024;
  localparam logic [31:0] REG_TABLE_SEL      = 32'h0028;
  localparam logic [31:0] REG_TABLE_ADDR     = 32'h002C;
  localparam logic [31:0] REG_TABLE_WORD_IDX = 32'h0030;
  localparam logic [31:0] REG_TABLE_WDATA    = 32'h0034;
  localparam logic [31:0] REG_TABLE_CMD      = 32'h0038;
  localparam logic [31:0] REG_STATE_BASE     = 32'h0400;

  // Asynchronous clocks: 250 MHz (s_clk) and 200 MHz (m_clk)
  logic s_clk = 1'b0;
  logic m_clk = 1'b0;
  initial forever #2.0 s_clk = ~s_clk;
  initial forever #2.5 m_clk = ~m_clk;

  logic s_rst_n = 1'b0;
  logic m_rst_n = 1'b0;

  // Slave AXI4-Lite interface (s_clk domain)
  logic        s_axi_awvalid;
  logic [31:0] s_axi_awaddr;
  logic        s_axi_awready;
  logic        s_axi_wvalid;
  logic [31:0] s_axi_wdata;
  logic [3:0]  s_axi_wstrb;
  logic        s_axi_wready;
  logic        s_axi_bvalid;
  logic [1:0]  s_axi_bresp;
  logic        s_axi_bready;
  logic        s_axi_arvalid;
  logic [31:0] s_axi_araddr;
  logic        s_axi_arready;
  logic        s_axi_rvalid;
  logic [31:0] s_axi_rdata;
  logic [1:0]  s_axi_rresp;
  logic        s_axi_rready;

  // Master AXI4-Lite interface (m_clk domain)
  logic        m_axi_awvalid;
  logic [31:0] m_axi_awaddr;
  logic        m_axi_awready;
  logic        m_axi_wvalid;
  logic [31:0] m_axi_wdata;
  logic [3:0]  m_axi_wstrb;
  logic        m_axi_wready;
  logic        m_axi_bvalid;
  logic [1:0]  m_axi_bresp;
  logic        m_axi_bready;
  logic        m_axi_arvalid;
  logic [31:0] m_axi_araddr;
  logic        m_axi_arready;
  logic        m_axi_rvalid;
  logic [31:0] m_axi_rdata;
  logic [1:0]  m_axi_rresp;
  logic        m_axi_rready;

  logic [15:0] status_vled;

  axi_lite_cdc_bridge u_dut_cdc (
      .s_clk         (s_clk),
      .s_rst_n       (s_rst_n),
      .s_axi_awvalid (s_axi_awvalid),
      .s_axi_awaddr  (s_axi_awaddr),
      .s_axi_awready (s_axi_awready),
      .s_axi_wvalid  (s_axi_wvalid),
      .s_axi_wdata   (s_axi_wdata),
      .s_axi_wstrb   (s_axi_wstrb),
      .s_axi_wready  (s_axi_wready),
      .s_axi_bvalid  (s_axi_bvalid),
      .s_axi_bresp   (s_axi_bresp),
      .s_axi_bready  (s_axi_bready),
      .s_axi_arvalid (s_axi_arvalid),
      .s_axi_araddr  (s_axi_araddr),
      .s_axi_arready (s_axi_arready),
      .s_axi_rvalid  (s_axi_rvalid),
      .s_axi_rdata   (s_axi_rdata),
      .s_axi_rresp   (s_axi_rresp),
      .s_axi_rready  (s_axi_rready),
      .m_clk         (m_clk),
      .m_rst_n       (m_rst_n),
      .m_axi_awvalid (m_axi_awvalid),
      .m_axi_awaddr  (m_axi_awaddr),
      .m_axi_awready (m_axi_awready),
      .m_axi_wvalid  (m_axi_wvalid),
      .m_axi_wdata   (m_axi_wdata),
      .m_axi_wstrb   (m_axi_wstrb),
      .m_axi_wready  (m_axi_wready),
      .m_axi_bvalid  (m_axi_bvalid),
      .m_axi_bresp   (m_axi_bresp),
      .m_axi_bready  (m_axi_bready),
      .m_axi_arvalid (m_axi_arvalid),
      .m_axi_araddr  (m_axi_araddr),
      .m_axi_arready (m_axi_arready),
      .m_axi_rvalid  (m_axi_rvalid),
      .m_axi_rdata   (m_axi_rdata),
      .m_axi_rresp   (m_axi_rresp),
      .m_axi_rready  (m_axi_rready)
  );

  csail2019_ocl_top #(
      .MOD_BITS       (MOD_BITS),
      .LIMB_W         (LIMB_W),
      .REDUNDANT_BITS (REDUNDANT_BITS),
      .FOLD_FACTOR    (FOLD_FACTOR),
      .TABLE_CHUNK_W  (TABLE_CHUNK_W),
      .READ_PHASES    (READ_PHASES),
      .TABLE_ROM_MODE (TABLE_ROM_MODE),
      .MEM_DIR        ("."),
      .CLK_CFG_ID     (4'd1)
  ) u_ocl_top (
      .clk           (m_clk),
      .rst_n         (m_rst_n),
      .s_axi_awvalid (m_axi_awvalid),
      .s_axi_awaddr  (m_axi_awaddr),
      .s_axi_awready (m_axi_awready),
      .s_axi_wvalid  (m_axi_wvalid),
      .s_axi_wdata   (m_axi_wdata),
      .s_axi_wstrb   (m_axi_wstrb),
      .s_axi_wready  (m_axi_wready),
      .s_axi_bvalid  (m_axi_bvalid),
      .s_axi_bresp   (m_axi_bresp),
      .s_axi_bready  (m_axi_bready),
      .s_axi_arvalid (m_axi_arvalid),
      .s_axi_araddr  (m_axi_araddr),
      .s_axi_arready (m_axi_arready),
      .s_axi_rvalid  (m_axi_rvalid),
      .s_axi_rdata   (m_axi_rdata),
      .s_axi_rresp   (m_axi_rresp),
      .s_axi_rready  (m_axi_rready),
      .status_vled   (status_vled)
  );

  // Mode 0: simultaneous AW+W; Mode 1: AW 3 cycles before W; Mode 2: W 3 cycles before AW
  task automatic axil_write(input logic [31:0] addr, input logic [31:0] data, input int mode);
    int timeout;
    if (mode == 0) begin
      @(negedge s_clk);
      s_axi_awvalid = 1'b1;
      s_axi_awaddr  = addr;
      s_axi_wvalid  = 1'b1;
      s_axi_wdata   = data;
      s_axi_wstrb   = 4'hF;
      s_axi_bready  = 1'b1;
      begin
        logic aw_done, w_done;
        aw_done = 1'b0;
        w_done  = 1'b0;
        while (!(aw_done && w_done)) begin
          @(posedge s_clk);
          if (s_axi_awvalid && s_axi_awready) aw_done = 1'b1;
          if (s_axi_wvalid  && s_axi_wready)  w_done  = 1'b1;
          @(negedge s_clk);
          if (aw_done) s_axi_awvalid = 1'b0;
          if (w_done)  s_axi_wvalid  = 1'b0;
        end
      end
    end else if (mode == 1) begin
      @(negedge s_clk);
      s_axi_awvalid = 1'b1;
      s_axi_awaddr  = addr;
      s_axi_bready  = 1'b1;
      while (1) begin
        @(posedge s_clk);
        if (s_axi_awvalid && s_axi_awready) begin
          @(negedge s_clk);
          s_axi_awvalid = 1'b0;
          break;
        end
      end
      repeat (3) @(negedge s_clk);
      s_axi_wvalid = 1'b1;
      s_axi_wdata  = data;
      s_axi_wstrb  = 4'hF;
      while (1) begin
        @(posedge s_clk);
        if (s_axi_wvalid && s_axi_wready) begin
          @(negedge s_clk);
          s_axi_wvalid = 1'b0;
          break;
        end
      end
    end else begin
      @(negedge s_clk);
      s_axi_wvalid = 1'b1;
      s_axi_wdata  = data;
      s_axi_wstrb  = 4'hF;
      s_axi_bready = 1'b1;
      while (1) begin
        @(posedge s_clk);
        if (s_axi_wvalid && s_axi_wready) begin
          @(negedge s_clk);
          s_axi_wvalid = 1'b0;
          break;
        end
      end
      repeat (3) @(negedge s_clk);
      s_axi_awvalid = 1'b1;
      s_axi_awaddr  = addr;
      while (1) begin
        @(posedge s_clk);
        if (s_axi_awvalid && s_axi_awready) begin
          @(negedge s_clk);
          s_axi_awvalid = 1'b0;
          break;
        end
      end
    end

    timeout = 0;
    while (!s_axi_bvalid) begin
      @(posedge s_clk);
      timeout = timeout + 1;
      if (timeout > 200) begin
        $fatal(1, "[CDC TB] Timeout waiting for BVALID (addr=0x%08X mode=%0d)", addr, mode);
      end
    end
    if (s_axi_bresp !== 2'b00) begin
      $fatal(1, "[CDC TB] Unexpected BRESP=%b (addr=0x%08X)", s_axi_bresp, addr);
    end
    @(negedge s_clk);
    s_axi_bready = 1'b0;
  endtask

  task automatic axil_read(input logic [31:0] addr, output logic [31:0] data);
    int timeout;
    @(negedge s_clk);
    s_axi_arvalid = 1'b1;
    s_axi_araddr  = addr;
    s_axi_rready  = 1'b1;
    while (1) begin
      @(posedge s_clk);
      if (s_axi_arvalid && s_axi_arready) begin
        @(negedge s_clk);
        s_axi_arvalid = 1'b0;
        break;
      end
    end
    timeout = 0;
    while (!s_axi_rvalid) begin
      @(posedge s_clk);
      timeout = timeout + 1;
      if (timeout > 200) begin
        $fatal(1, "[CDC TB] Timeout waiting for RVALID (addr=0x%08X)", addr);
      end
    end
    if (s_axi_rresp !== 2'b00) begin
      $fatal(1, "[CDC TB] Unexpected RRESP=%b (addr=0x%08X)", s_axi_rresp, addr);
    end
    data = s_axi_rdata;
    @(negedge s_clk);
    s_axi_rready = 1'b0;
  endtask

  initial begin
    logic [31:0] rdata;
    logic [31:0] exp_build_id;
    logic [31:0] exp_clk_cfg;
    logic [31:0] st_word;
    int polls;

    s_axi_awvalid = 1'b0;
    s_axi_awaddr  = 32'b0;
    s_axi_wvalid  = 1'b0;
    s_axi_wdata   = 32'b0;
    s_axi_wstrb   = 4'b0;
    s_axi_bready  = 1'b0;
    s_axi_arvalid = 1'b0;
    s_axi_araddr  = 32'b0;
    s_axi_rready  = 1'b0;

    repeat (6) @(posedge s_clk);
    m_rst_n = 1'b1;
    repeat (4) @(posedge s_clk);
    s_rst_n = 1'b1;
    repeat (4) @(posedge s_clk);

    // 1. Check BUILD_ID and CLK_CFG metadata across async CDC
    exp_build_id = {8'hC5, 4'h1, FOLD_FACTOR[3:0], NUM_LIMBS[7:0], READ_PHASES[3:0], TABLE_CHUNK_W[3:0]};
    exp_clk_cfg  = {MOD_BITS[11:0], CYC_PER_ITER[7:0], LIMB_W[4:0], REDUNDANT_BITS[2:0], 4'd1};

    axil_read(REG_BUILD_ID, rdata);
    if (rdata !== exp_build_id) begin
      $fatal(1, "[CDC TB] BUILD_ID mismatch: got 0x%08X exp 0x%08X", rdata, exp_build_id);
    end
    axil_read(REG_CLK_CFG, rdata);
    if (rdata !== exp_clk_cfg) begin
      $fatal(1, "[CDC TB] CLK_CFG mismatch: got 0x%08X exp 0x%08X", rdata, exp_clk_cfg);
    end

    // 2. Test simultaneous AW+W (mode 0), AW-before-W (mode 1), W-before-AW (mode 2)
    //    and back-to-back writes/reads on STATE_LIMB registers.
    for (int j = 0; j < NUM_LIMBS; j++) begin
      axil_write(REG_STATE_BASE + (j * 4), 32'h0001_0000 + j * 32'h0111, j % 3);
    end
    for (int j = 0; j < NUM_LIMBS; j++) begin
      axil_read(REG_STATE_BASE + (j * 4), rdata);
      if (rdata !== (32'h0001_0000 + j * 32'h0111)) begin
        $fatal(1, "[CDC TB] STATE_LIMB[%0d] mismatch: got 0x%08X exp 0x%08X",
               j, rdata, 32'h0001_0000 + j * 32'h0111);
      end
    end

    // 3. Back-to-back TARGET_ITER / CHKPT_INT writes across all 3 AW/W orderings
    axil_write(REG_TARGET_ITER_LO, 32'd4, 1);
    axil_write(REG_TARGET_ITER_HI, 32'd0, 2);
    axil_write(REG_CHKPT_INT_LO, 32'd0, 0);
    axil_write(REG_CHKPT_INT_HI, 32'd0, 1);

    axil_read(REG_TARGET_ITER_LO, rdata);
    if (rdata !== 32'd4) $fatal(1, "[CDC TB] TARGET_ITER_LO mismatch: got %0d", rdata);
    axil_read(REG_TARGET_ITER_HI, rdata);
    if (rdata !== 32'd0) $fatal(1, "[CDC TB] TARGET_ITER_HI mismatch: got %0d", rdata);

    // 4. Initialize entry addr=0 across all tables to 0 (avoids X propagation in 4-state xsim)
    //    and commit tables so the full solver FSM runs cleanly over async CDC.
    for (int t = 0; t < NUM_TABLES; t++) begin
      axil_write(REG_TABLE_SEL, t[31:0], 0);
      axil_write(REG_TABLE_ADDR, 32'd0, 1);
      for (int w = 0; w < WORDS_PER_ENTRY; w++) begin
        axil_write(REG_TABLE_WORD_IDX, w[31:0], 2);
        axil_write(REG_TABLE_WDATA, 32'd0, 0);
        axil_write(REG_TABLE_CMD, 32'h0000_0001, 1); // WR_STROBE
      end
    end
    axil_write(REG_TABLE_CMD, 32'h0000_0002, 1); // COMMIT_VALID

    // Load initial state W(0) = 2
    axil_write(REG_STATE_BASE, 32'd2, 2);
    for (int j = 1; j < NUM_LIMBS; j++) begin
      axil_write(REG_STATE_BASE + (j * 4), 32'd0, 0);
    end

    // Start 4-iteration run and poll until DONE
    axil_write(REG_CTRL, 32'h0000_0001, 0); // START
    st_word = 32'b0;
    polls   = 0;
    while (st_word[1:0] !== 2'd3) begin
      axil_read(REG_STATUS, st_word);
      polls = polls + 1;
      if (polls > 500) begin
        $fatal(1, "[CDC TB] Timeout waiting for DONE (status=0x%08X)", st_word);
      end
    end

    axil_read(REG_CURR_ITER_LO, rdata);
    if (rdata !== 32'd4) $fatal(1, "[CDC TB] CURR_ITER_LO mismatch: got %0d exp 4", rdata);
    axil_read(REG_CURR_ITER_HI, rdata);
    if (rdata !== 32'd0) $fatal(1, "[CDC TB] CURR_ITER_HI mismatch: got %0d exp 0", rdata);

    // Verify 2^(2^4) = 2^16 = 65536 = 1 << 16 => limb[1] == 1, limb[0] == 0 (since tables=0)
    axil_read(REG_STATE_BASE + 0, rdata);
    if (rdata !== 32'd0) $fatal(1, "[CDC TB] Expected limb[0]=0 after 4 squarings of 2, got %0d", rdata);
    axil_read(REG_STATE_BASE + 4, rdata);
    if (rdata !== 32'd1) $fatal(1, "[CDC TB] Expected limb[1]=1 after 4 squarings of 2, got %0d", rdata);

    $display("[TB] ALL CDC TESTS PASSED (250 MHz s_clk <-> 200 MHz m_clk, %0d polls)", polls);
    $finish;
  end

endmodule
