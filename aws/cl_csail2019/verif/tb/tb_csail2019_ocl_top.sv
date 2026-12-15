`timescale 1ns/1ps

`ifdef HAVE_OCL_SIM_DEFINES
`include "ocl_sim_defines.svh"
`endif

`ifndef OCL_SIM_MOD_BITS
`define OCL_SIM_MOD_BITS 128
`endif
`ifndef OCL_SIM_FOLD_FACTOR
`define OCL_SIM_FOLD_FACTOR 4
`endif
`ifndef OCL_SIM_TABLE_CHUNK_W
`define OCL_SIM_TABLE_CHUNK_W 8
`endif
`ifndef OCL_SIM_READ_PHASES
`define OCL_SIM_READ_PHASES 1
`endif
`ifndef OCL_SIM_TABLE_ROM_MODE
`define OCL_SIM_TABLE_ROM_MODE 0
`endif
`ifndef OCL_SIM_NUM_STEPS
`define OCL_SIM_NUM_STEPS 20
`endif
`ifndef OCL_SIM_VEC_DIR
`define OCL_SIM_VEC_DIR "."
`endif
`ifndef OCL_SIM_MEM_DIR
`define OCL_SIM_MEM_DIR "."
`endif

module tb_csail2019_ocl_top;

  import csail2019_pkg::*;

  localparam int       MOD_BITS        = `OCL_SIM_MOD_BITS;
  localparam int       LIMB_W          = DEFAULT_LIMB_W;
  localparam int       REDUNDANT_BITS  = DEFAULT_REDUNDANT_BITS;
  localparam int       FOLD_FACTOR     = `OCL_SIM_FOLD_FACTOR;
  localparam int       TABLE_CHUNK_W   = `OCL_SIM_TABLE_CHUNK_W;
  localparam int       READ_PHASES     = `OCL_SIM_READ_PHASES;
  localparam bit       TABLE_ROM_MODE  = `OCL_SIM_TABLE_ROM_MODE;
  localparam int       NUM_STEPS       = `OCL_SIM_NUM_STEPS;
  localparam string    VEC_DIR         = `OCL_SIM_VEC_DIR;
  localparam string    MEM_DIR         = `OCL_SIM_MEM_DIR;
  localparam logic [3:0] CLK_CFG_ID    = 4'd0;

  localparam int BASE_LIMBS      = MOD_BITS / LIMB_W;
  localparam int NUM_LIMBS       = BASE_LIMBS + 1;
  localparam int LIMB_BITS       = LIMB_W + REDUNDANT_BITS;
  localparam int WINDOW_LIMBS    = BASE_LIMBS / FOLD_FACTOR;
  localparam int REDUCE_LIMBS    = WINDOW_LIMBS + 3;
  localparam int NUM_CHUNKS      = num_chunks_for_limb(LIMB_BITS, TABLE_CHUNK_W);
  localparam int WORDS_PER_ENTRY = (MOD_BITS + 31) / 32;
  localparam int CYC_PER_ITER    = (FOLD_FACTOR * (READ_PHASES + 3)) + 2;

  localparam logic [31:0] ADDR_CTRL           = 32'h0000_0000;
  localparam logic [31:0] ADDR_STATUS         = 32'h0000_0004;
  localparam logic [31:0] ADDR_BUILD_ID       = 32'h0000_0008;
  localparam logic [31:0] ADDR_CLK_CFG        = 32'h0000_000C;
  localparam logic [31:0] ADDR_TARGET_ITER_LO = 32'h0000_0010;
  localparam logic [31:0] ADDR_TARGET_ITER_HI = 32'h0000_0014;
  localparam logic [31:0] ADDR_CURR_ITER_LO   = 32'h0000_0018;
  localparam logic [31:0] ADDR_CURR_ITER_HI   = 32'h0000_001C;
  localparam logic [31:0] ADDR_CHKPT_INT_LO   = 32'h0000_0020;
  localparam logic [31:0] ADDR_CHKPT_INT_HI   = 32'h0000_0024;
  localparam logic [31:0] ADDR_TABLE_SEL      = 32'h0000_0028;
  localparam logic [31:0] ADDR_TABLE_ADDR     = 32'h0000_002C;
  localparam logic [31:0] ADDR_TABLE_WORD_IDX = 32'h0000_0030;
  localparam logic [31:0] ADDR_TABLE_WDATA    = 32'h0000_0034;
  localparam logic [31:0] ADDR_TABLE_CMD      = 32'h0000_0038;
  localparam logic [31:0] ADDR_STATE_BASE     = 32'h0000_0400;

  logic        clk;
  logic        rst_n;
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
  logic [15:0] status_vled;

  logic [LIMB_BITS-1:0] init_mem [0:NUM_LIMBS-1];
  logic [LIMB_BITS-1:0] exp_mem  [0:(NUM_STEPS*NUM_LIMBS)-1];
  logic [LIMB_BITS-1:0] adv_mem  [0:NUM_LIMBS-1];
  logic [MOD_BITS-1:0]  tbl_mem  [0:(1<<TABLE_CHUNK_W)-1];

  int err_count;
  int cyc_count;

  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cyc_count <= 0;
    end else begin
      cyc_count <= cyc_count + 1;
    end
  end

  csail2019_ocl_top #(
      .MOD_BITS       (MOD_BITS),
      .LIMB_W         (LIMB_W),
      .REDUNDANT_BITS (REDUNDANT_BITS),
      .FOLD_FACTOR    (FOLD_FACTOR),
      .TABLE_CHUNK_W  (TABLE_CHUNK_W),
      .READ_PHASES    (READ_PHASES),
      .TABLE_ROM_MODE (TABLE_ROM_MODE),
      .MEM_DIR        (MEM_DIR),
      .CLK_CFG_ID     (CLK_CFG_ID)
  ) u_dut (
      .clk           (clk),
      .rst_n         (rst_n),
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
      .status_vled   (status_vled)
  );

  task automatic check_eq32(input string label, input logic [31:0] got, input logic [31:0] exp);
    begin
      if (got !== exp) begin
        $display("ERROR %s: got 0x%08x expected 0x%08x", label, got, exp);
        err_count = err_count + 1;
      end
    end
  endtask

  task automatic axi_write(
      input logic [31:0] addr,
      input logic [31:0] data,
      input logic [3:0]  strb = 4'hF,
      input int          mode = 0,
      input int          bready_delay = 0
  );
    bit aw_done;
    bit w_done;
    begin
      aw_done = 1'b0;
      w_done  = 1'b0;

      if (mode == 0) begin
        @(negedge clk);
        s_axi_awvalid = 1'b1;
        s_axi_awaddr  = addr;
        s_axi_wvalid  = 1'b1;
        s_axi_wdata   = data;
        s_axi_wstrb   = strb;
        while (!(aw_done && w_done)) begin
          @(posedge clk);
          if (s_axi_awvalid && s_axi_awready) aw_done = 1'b1;
          if (s_axi_wvalid  && s_axi_wready)  w_done  = 1'b1;
          @(negedge clk);
          if (aw_done) s_axi_awvalid = 1'b0;
          if (w_done)  s_axi_wvalid  = 1'b0;
        end
      end else if (mode == 1) begin
        // AW before W
        @(negedge clk);
        s_axi_awvalid = 1'b1;
        s_axi_awaddr  = addr;
        while (!aw_done) begin
          @(posedge clk);
          if (s_axi_awvalid && s_axi_awready) aw_done = 1'b1;
          @(negedge clk);
          if (aw_done) s_axi_awvalid = 1'b0;
        end
        @(negedge clk);
        s_axi_wvalid = 1'b1;
        s_axi_wdata  = data;
        s_axi_wstrb  = strb;
        while (!w_done) begin
          @(posedge clk);
          if (s_axi_wvalid && s_axi_wready) w_done = 1'b1;
          @(negedge clk);
          if (w_done) s_axi_wvalid = 1'b0;
        end
      end else begin
        // W before AW
        @(negedge clk);
        s_axi_wvalid = 1'b1;
        s_axi_wdata  = data;
        s_axi_wstrb  = strb;
        while (!w_done) begin
          @(posedge clk);
          if (s_axi_wvalid && s_axi_wready) w_done = 1'b1;
          @(negedge clk);
          if (w_done) s_axi_wvalid = 1'b0;
        end
        @(negedge clk);
        s_axi_awvalid = 1'b1;
        s_axi_awaddr  = addr;
        while (!aw_done) begin
          @(posedge clk);
          if (s_axi_awvalid && s_axi_awready) aw_done = 1'b1;
          @(negedge clk);
          if (aw_done) s_axi_awvalid = 1'b0;
        end
      end

      while (!s_axi_bvalid) begin
        @(posedge clk);
      end
      for (int d = 0; d < bready_delay; d = d + 1) begin
        @(negedge clk);
        s_axi_bready = 1'b0;
        @(posedge clk);
        if (s_axi_bvalid !== 1'b1) begin
          $display("ERROR: bvalid dropped before bready at addr 0x%08x", addr);
          err_count = err_count + 1;
        end
      end
      @(negedge clk);
      s_axi_bready = 1'b1;
      @(posedge clk);
      if (s_axi_bresp !== 2'b00) begin
        $display("ERROR: unexpected bresp=%b at addr 0x%08x", s_axi_bresp, addr);
        err_count = err_count + 1;
      end
      @(negedge clk);
      s_axi_bready = 1'b0;
    end
  endtask

  task automatic axi_read(
      input  logic [31:0] addr,
      output logic [31:0] data,
      input  int          rready_delay = 0
  );
    bit ar_done;
    begin
      ar_done = 1'b0;
      @(negedge clk);
      s_axi_arvalid = 1'b1;
      s_axi_araddr  = addr;
      while (!ar_done) begin
        @(posedge clk);
        if (s_axi_arvalid && s_axi_arready) ar_done = 1'b1;
        @(negedge clk);
        if (ar_done) s_axi_arvalid = 1'b0;
      end

      while (!s_axi_rvalid) begin
        @(posedge clk);
      end
      for (int d = 0; d < rready_delay; d = d + 1) begin
        @(negedge clk);
        s_axi_rready = 1'b0;
        @(posedge clk);
        if (s_axi_rvalid !== 1'b1) begin
          $display("ERROR: rvalid dropped before rready at addr 0x%08x", addr);
          err_count = err_count + 1;
        end
      end
      @(negedge clk);
      s_axi_rready = 1'b1;
      @(posedge clk);
      data = s_axi_rdata;
      if (s_axi_rresp !== 2'b00) begin
        $display("ERROR: unexpected rresp=%b at addr 0x%08x", s_axi_rresp, addr);
        err_count = err_count + 1;
      end
      @(negedge clk);
      s_axi_rready = 1'b0;
    end
  endtask

  task automatic read_curr_iter(output logic [63:0] val);
    logic [31:0] lo;
    logic [31:0] hi;
    begin
      axi_read(ADDR_CURR_ITER_LO, lo, 0);
      axi_read(ADDR_CURR_ITER_HI, hi, 0);
      val = {hi, lo};
    end
  endtask

  task automatic write_state_mem(input bit use_max);
    logic [31:0] wval;
    int mode;
    int bdelay;
    begin
      for (int j = 0; j < NUM_LIMBS; j = j + 1) begin
        wval   = use_max ? 32'({LIMB_BITS{1'b1}}) : 32'(init_mem[j]);
        mode   = j % 3;
        bdelay = (j == 0) ? 2 : 0;
        axi_write(ADDR_STATE_BASE + (j * 4), wval, 4'hF, mode, bdelay);
      end
    end
  endtask

  task automatic check_state_against_exp(input int step_idx);
    logic [31:0] rval;
    logic [31:0] exp_val;
    int rdelay;
    begin
      for (int j = 0; j < NUM_LIMBS; j = j + 1) begin
        rdelay = (j == 0) ? 2 : 0;
        axi_read(ADDR_STATE_BASE + (j * 4), rval, rdelay);
        exp_val = 32'(exp_mem[((step_idx - 1) * NUM_LIMBS) + j]);
        if (rval !== exp_val) begin
          $display(
              "ERROR step=%0d limb=%0d: got 0x%08x expected 0x%08x",
              step_idx,
              j,
              rval,
              exp_val
          );
          err_count = err_count + 1;
        end
      end
    end
  endtask

  task automatic load_tables_via_ocl();
    int tsel;
    int depth;
    logic [(WORDS_PER_ENTRY*32)-1:0] padded;
    logic [31:0] tmp_word;
    begin
      tsel = 0;
      for (int u = 0; u < REDUCE_LIMBS; u = u + 1) begin
        for (int p = 0; p < NUM_CHUNKS; p = p + 1) begin
          $readmemh($sformatf("%s/table_u%03d_p%0d.mem", MEM_DIR, u, p), tbl_mem);
          depth = 1 << chunk_width(LIMB_BITS, TABLE_CHUNK_W, p);

          if (tsel == 0) begin
            // Explicit write strobe path with AUTO_INC_EN=0
            axi_write(ADDR_TABLE_CMD, 32'h0000_0000);
            axi_write(ADDR_TABLE_SEL, 32'(tsel));
            for (int addr = 0; addr < depth; addr = addr + 1) begin
              padded = (WORDS_PER_ENTRY * 32)'(tbl_mem[addr]);
              axi_write(ADDR_TABLE_ADDR, 32'(addr));
              for (int w_idx = 0; w_idx < WORDS_PER_ENTRY; w_idx = w_idx + 1) begin
                axi_write(ADDR_TABLE_WORD_IDX, 32'(w_idx), 4'hF, (w_idx % 3), 0);
                axi_write(ADDR_TABLE_WDATA, padded[w_idx * 32 +: 32], 4'hF, ((addr + w_idx) % 3), 0);
                axi_write(ADDR_TABLE_CMD, 32'h0000_0001);
              end
            end
          end else begin
            // Burst stream with AUTO_INC_EN=1 on remaining tables
            if (tsel == 1) begin
              axi_write(ADDR_TABLE_CMD, 32'h0000_0004);
              axi_read(ADDR_TABLE_CMD, tmp_word);
              check_eq32("TABLE_CMD AUTO_INC_EN=1", tmp_word, 32'h0000_0004);
            end
            axi_write(ADDR_TABLE_SEL, 32'(tsel));
            axi_write(ADDR_TABLE_ADDR, 32'd0);
            axi_write(ADDR_TABLE_WORD_IDX, 32'd0);
            for (int addr = 0; addr < depth; addr = addr + 1) begin
              padded = (WORDS_PER_ENTRY * 32)'(tbl_mem[addr]);
              for (int w_idx = 0; w_idx < WORDS_PER_ENTRY; w_idx = w_idx + 1) begin
                axi_write(ADDR_TABLE_WDATA, padded[w_idx * 32 +: 32]);
              end
            end
            if (tsel == 1) begin
              logic [31:0] addr_after;
              logic [31:0] widx_after;
              axi_read(ADDR_TABLE_ADDR, addr_after);
              axi_read(ADDR_TABLE_WORD_IDX, widx_after);
              check_eq32("AUTO_INC wrapped TABLE_ADDR", addr_after, 32'(depth & ((1 << TABLE_CHUNK_W) - 1)));
              check_eq32("AUTO_INC wrapped TABLE_WORD_IDX", widx_after, 32'd0);
            end
          end

          tsel = tsel + 1;
        end
      end

      // Commit tables_loaded = 1 and clear AUTO_INC_EN
      axi_write(ADDR_TABLE_CMD, 32'h0000_0002);
    end
  endtask

  task automatic poll_until_not_run(output logic [31:0] status_out, input int max_polls);
    int polls;
    begin
      polls = 0;
      axi_read(ADDR_STATUS, status_out);
      while ((status_out[1:0] == 2'd1) && (polls < max_polls)) begin
        repeat (4) @(posedge clk);
        axi_read(ADDR_STATUS, status_out);
        polls = polls + 1;
      end
      if (status_out[1:0] == 2'd1) begin
        $display("ERROR: timeout waiting for solver to exit STATE_RUN");
        err_count = err_count + 1;
      end
    end
  endtask

  initial begin
    logic [31:0] rval;
    logic [31:0] status_val;
    logic [31:0] exp_build_id;
    logic [31:0] exp_clk_cfg;
    logic [63:0] iter_val;
    int          paused_step;

    $readmemh($sformatf("%s/initial_state.hex", VEC_DIR), init_mem);
    $readmemh($sformatf("%s/expected_states.hex", VEC_DIR), exp_mem);
    $readmemh($sformatf("%s/adversarial_expected.hex", VEC_DIR), adv_mem);

    err_count     = 0;
    rst_n         = 1'b0;
    s_axi_awvalid = 1'b0;
    s_axi_awaddr  = 32'd0;
    s_axi_wvalid  = 1'b0;
    s_axi_wdata   = 32'd0;
    s_axi_wstrb   = 4'd0;
    s_axi_bready  = 1'b0;
    s_axi_arvalid = 1'b0;
    s_axi_araddr  = 32'd0;
    s_axi_rready  = 1'b0;

    repeat (6) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // Test 1: Metadata & initial STATUS
    exp_build_id = {8'hC5, 4'h1, 4'(FOLD_FACTOR), 8'(NUM_LIMBS), 4'(READ_PHASES), 4'(TABLE_CHUNK_W)};
    exp_clk_cfg  = {12'(MOD_BITS), 8'(CYC_PER_ITER), 5'(LIMB_W), 3'(REDUNDANT_BITS), CLK_CFG_ID};
    axi_read(ADDR_BUILD_ID, rval, 1);
    check_eq32("BUILD_ID", rval, exp_build_id);
    axi_read(ADDR_CLK_CFG, rval, 0);
    check_eq32("CLK_CFG", rval, exp_clk_cfg);
    axi_read(ADDR_STATUS, rval, 0);
    check_eq32("Initial STATUS", rval, {27'd0, 1'b0, TABLE_ROM_MODE, TABLE_ROM_MODE, 2'd0});
    if (status_vled[4:0] !== {1'b0, TABLE_ROM_MODE, TABLE_ROM_MODE, 2'd0}) begin
      $display("ERROR: unexpected initial status_vled[4:0]=%b", status_vled[4:0]);
      err_count = err_count + 1;
    end

    // Test 2 & 3: TABLES_LOADED gating and runtime table loading
    if (!TABLE_ROM_MODE) begin
      axi_write(ADDR_TARGET_ITER_LO, 32'd1);
      axi_write(ADDR_CTRL, 32'h0000_0001);
      axi_read(ADDR_STATUS, rval);
      check_eq32("START ignored before TABLES_LOADED", rval & 32'h3, 32'd0);

      $display("[OCL_TB] Loading runtime tables over AXI4-Lite...");
      load_tables_via_ocl();
      axi_read(ADDR_STATUS, rval);
      check_eq32("STATUS after TABLE_CMD.COMMIT_VALID", rval, 32'h0000_0004);
    end else begin
      $display("[OCL_TB] TABLE_ROM_MODE=1 enabled; skipping AXI table load.");
    end

    // Test 4: Write initial state, read back, configure TARGET_ITER and CHKPT_INT=5, START
    write_state_mem(1'b0);
    for (int j = 0; j < NUM_LIMBS; j = j + 1) begin
      axi_read(ADDR_STATE_BASE + (j * 4), rval, (j == 1) ? 1 : 0);
      check_eq32($sformatf("init STATE_LIMB[%0d]", j), rval, 32'(init_mem[j]));
    end

    axi_write(ADDR_TARGET_ITER_LO, 32'(NUM_STEPS));
    axi_write(ADDR_TARGET_ITER_HI, 32'd0);
    axi_write(ADDR_CHKPT_INT_LO, 32'd5);
    axi_write(ADDR_CHKPT_INT_HI, 32'd0);
    axi_write(ADDR_CTRL, 32'h0000_0001);

    // Test 5: Checkpoint auto-pause at step 5
    poll_until_not_run(status_val, 5000);
    check_eq32("Checkpoint 5 STATE", status_val & 32'h3, 32'd2);
    check_eq32("Checkpoint 5 PAUSE_REQ", {31'd0, status_val[4]}, 32'd0);

    read_curr_iter(iter_val);
    if (iter_val !== 64'd5) begin
      $display("ERROR: expected checkpoint CURR_ITER=5, got %0d", iter_val);
      err_count = err_count + 1;
    end

    // Verify TARGET_ITER writes ignored while PAUSED
    axi_write(ADDR_TARGET_ITER_LO, 32'hDEAD_BEEF);
    axi_read(ADDR_TARGET_ITER_LO, rval);
    check_eq32("TARGET_ITER protected in PAUSED", rval, 32'(NUM_STEPS));

    check_state_against_exp(5);
    axi_write(ADDR_CTRL, 32'h0000_0004); // RESUME

    // Test 6: Host PAUSE_REQ mid-run before reaching step 10
    axi_write(ADDR_CTRL, 32'h0000_0002); // PAUSE_REQ=1
    poll_until_not_run(status_val, 5000);
    check_eq32("Host pause STATE", status_val & 32'h3, 32'd2);
    axi_read(ADDR_CTRL, rval);
    check_eq32("CTRL readback while PAUSE_REQ=1", rval, 32'h0000_0002);
    read_curr_iter(iter_val);
    paused_step = int'(iter_val);
    if ((paused_step <= 5) || (paused_step >= NUM_STEPS)) begin
      $display("ERROR: unexpected host paused_step=%0d", paused_step);
      err_count = err_count + 1;
    end else begin
      check_state_against_exp(paused_step);
    end
    axi_write(ADDR_CTRL, 32'h0000_0004); // RESUME (must auto-clear PAUSE_REQ)
    axi_read(ADDR_CTRL, rval);
    check_eq32("CTRL PAUSE_REQ cleared after RESUME", rval, 32'd0);

    // Test 7: Finish through any remaining chkpt_interval=5 pauses to STATE_DONE
    poll_until_not_run(status_val, 10000);
    while (status_val[1:0] == 2'd2) begin
      read_curr_iter(iter_val);
      check_state_against_exp(int'(iter_val));
      axi_write(ADDR_CTRL, 32'h0000_0004);
      poll_until_not_run(status_val, 10000);
    end
    check_eq32("Final STATE_DONE", status_val & 32'h3, 32'd3);

    read_curr_iter(iter_val);
    if (iter_val !== 64'(NUM_STEPS)) begin
      $display("ERROR: expected final CURR_ITER=%0d, got %0d", NUM_STEPS, iter_val);
      err_count = err_count + 1;
    end
    check_state_against_exp(NUM_STEPS);

    // Test 8: SOFT_RESET preserves TABLES_LOADED and runs 1-step adversarial contraction
    axi_write(ADDR_CTRL, 32'h0000_0008); // SOFT_RESET
    axi_read(ADDR_STATUS, status_val);
    check_eq32("STATUS after SOFT_RESET", status_val, {27'd0, 1'b0, TABLE_ROM_MODE, 1'b1, 2'd0});
    read_curr_iter(iter_val);
    if (iter_val !== 64'd0) begin
      $display("ERROR: expected CURR_ITER=0 after SOFT_RESET, got %0d", iter_val);
      err_count = err_count + 1;
    end

    write_state_mem(1'b1);
    axi_write(ADDR_TARGET_ITER_LO, 32'd1);
    axi_write(ADDR_TARGET_ITER_HI, 32'd0);
    axi_write(ADDR_CHKPT_INT_LO, 32'd0);
    axi_write(ADDR_CHKPT_INT_HI, 32'd0);
    axi_write(ADDR_CTRL, 32'h0000_0001);
    poll_until_not_run(status_val, 5000);
    check_eq32("Adversarial STATE_DONE", status_val & 32'h3, 32'd3);
    for (int j = 0; j < NUM_LIMBS; j = j + 1) begin
      axi_read(ADDR_STATE_BASE + (j * 4), rval);
      check_eq32($sformatf("adversarial limb=%0d", j), rval, 32'(adv_mem[j]));
    end

    if (err_count == 0) begin
      $display("[TB] ALL OCL TESTS PASSED (0 errors)");
      $finish;
    end else begin
      $fatal(1, "[TB] FAILED with %0d errors", err_count);
    end
  end

endmodule
