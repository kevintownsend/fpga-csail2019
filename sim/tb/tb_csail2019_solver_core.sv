`timescale 1ns/1ps

`ifdef HAVE_SIM_DEFINES
`include "sim_defines.svh"
`endif

`ifndef SIM_MOD_BITS
`define SIM_MOD_BITS 128
`endif
`ifndef SIM_FOLD_FACTOR
`define SIM_FOLD_FACTOR 4
`endif
`ifndef SIM_TABLE_CHUNK_W
`define SIM_TABLE_CHUNK_W 8
`endif
`ifndef SIM_READ_PHASES
`define SIM_READ_PHASES 1
`endif
`ifndef SIM_TABLE_ROM_MODE
`define SIM_TABLE_ROM_MODE 0
`endif
`ifndef SIM_NUM_STEPS
`define SIM_NUM_STEPS 20
`endif
`ifndef SIM_VEC_DIR
`define SIM_VEC_DIR "."
`endif
`ifndef SIM_MEM_DIR
`define SIM_MEM_DIR "."
`endif

module tb_csail2019_solver_core;

  import csail2019_pkg::*;

  localparam int    MOD_BITS        = `SIM_MOD_BITS;
  localparam int    LIMB_W          = DEFAULT_LIMB_W;
  localparam int    REDUNDANT_BITS  = DEFAULT_REDUNDANT_BITS;
  localparam int    FOLD_FACTOR     = `SIM_FOLD_FACTOR;
  localparam int    TABLE_CHUNK_W   = `SIM_TABLE_CHUNK_W;
  localparam int    READ_PHASES     = `SIM_READ_PHASES;
  localparam bit    TABLE_ROM_MODE  = `SIM_TABLE_ROM_MODE;
  localparam int    NUM_STEPS       = `SIM_NUM_STEPS;
  localparam string VEC_DIR         = `SIM_VEC_DIR;
  localparam string MEM_DIR         = `SIM_MEM_DIR;

  localparam int BASE_LIMBS      = MOD_BITS / LIMB_W;
  localparam int NUM_LIMBS       = BASE_LIMBS + 1;
  localparam int LIMB_BITS       = LIMB_W + REDUNDANT_BITS;
  localparam int WINDOW_LIMBS    = BASE_LIMBS / FOLD_FACTOR;
  localparam int REDUCE_LIMBS    = WINDOW_LIMBS + 3;
  localparam int NUM_CHUNKS      = num_chunks_for_limb(LIMB_BITS, TABLE_CHUNK_W);
  localparam int NUM_TABLES      = REDUCE_LIMBS * NUM_CHUNKS;
  localparam int TBL_SEL_W       = clog2_safe(NUM_TABLES);
  localparam int ADDR_W          = TABLE_CHUNK_W;
  localparam int WORDS_PER_ENTRY = (MOD_BITS + 31) / 32;
  localparam int WORD_IDX_W      = clog2_safe(WORDS_PER_ENTRY);
  localparam int LIMB_IDX_W      = clog2_safe(NUM_LIMBS);
  localparam int CYC_PER_ITER    = (FOLD_FACTOR * (READ_PHASES + 7)) + 9;

  logic                        clk;
  logic                        rst_n;
  logic                        start;
  logic                        pause_req;
  logic                        resume;
  logic                        soft_reset;
  logic [63:0]                 target_iter;
  logic [63:0]                 chkpt_interval;
  logic                        state_wr_en;
  logic [LIMB_IDX_W-1:0]       state_wr_idx;
  logic [LIMB_BITS-1:0]        state_wr_data;
  logic [LIMB_IDX_W-1:0]       state_rd_idx;
  logic [LIMB_BITS-1:0]        state_rd_data;
  logic                        tbl_wr_en;
  logic [TBL_SEL_W-1:0]        tbl_wr_sel;
  logic [ADDR_W-1:0]           tbl_wr_addr;
  logic [WORD_IDX_W-1:0]       tbl_wr_word_idx;
  logic [31:0]                 tbl_wr_data;
  solver_state_e               state;
  logic [63:0]                 curr_iter;
  logic                        iter_done_pulse;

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

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cyc_count <= 0;
    end else begin
      cyc_count <= cyc_count + 1;
    end
  end

  csail2019_solver_core #(
      .MOD_BITS       (MOD_BITS),
      .LIMB_W         (LIMB_W),
      .REDUNDANT_BITS (REDUNDANT_BITS),
      .FOLD_FACTOR    (FOLD_FACTOR),
      .TABLE_CHUNK_W  (TABLE_CHUNK_W),
      .READ_PHASES    (READ_PHASES),
      .TABLE_ROM_MODE (TABLE_ROM_MODE),
      .MEM_DIR        (MEM_DIR)
  ) u_dut (
      .clk             (clk),
      .rst_n           (rst_n),
      .start           (start),
      .pause_req       (pause_req),
      .resume          (resume),
      .soft_reset      (soft_reset),
      .target_iter     (target_iter),
      .chkpt_interval  (chkpt_interval),
      .state_wr_en     (state_wr_en),
      .state_wr_idx    (state_wr_idx),
      .state_wr_data   (state_wr_data),
      .state_rd_idx    (state_rd_idx),
      .state_rd_data   (state_rd_data),
      .tbl_wr_en       (tbl_wr_en),
      .tbl_wr_sel      (tbl_wr_sel),
      .tbl_wr_addr     (tbl_wr_addr),
      .tbl_wr_word_idx (tbl_wr_word_idx),
      .tbl_wr_data     (tbl_wr_data),
      .state           (state),
      .curr_iter       (curr_iter),
      .iter_done_pulse (iter_done_pulse)
  );

  task automatic load_initial_state();
    begin
      for (int j = 0; j < NUM_LIMBS; j = j + 1) begin
        @(negedge clk);
        state_wr_en   = 1'b1;
        state_wr_idx  = LIMB_IDX_W'(j);
        state_wr_data = init_mem[j];
      end
      @(negedge clk);
      state_wr_en   = 1'b0;
      state_wr_idx  = '0;
      state_wr_data = '0;
    end
  endtask

  task automatic load_all_max_state();
    begin
      for (int j = 0; j < NUM_LIMBS; j = j + 1) begin
        @(negedge clk);
        state_wr_en   = 1'b1;
        state_wr_idx  = LIMB_IDX_W'(j);
        state_wr_data = {LIMB_BITS{1'b1}};
      end
      @(negedge clk);
      state_wr_en   = 1'b0;
      state_wr_idx  = '0;
      state_wr_data = '0;
    end
  endtask

  task automatic load_runtime_tables();
    int tsel;
    int depth;
    logic [(WORDS_PER_ENTRY*32)-1:0] padded;
    begin
      tsel = 0;
      for (int u = 0; u < REDUCE_LIMBS; u = u + 1) begin
        for (int p = 0; p < NUM_CHUNKS; p = p + 1) begin
          $readmemh($sformatf("%s/table_u%03d_p%0d.mem", MEM_DIR, u, p), tbl_mem);
          depth = 1 << chunk_width(LIMB_BITS, TABLE_CHUNK_W, p);
          for (int addr = 0; addr < depth; addr = addr + 1) begin
            padded = (WORDS_PER_ENTRY * 32)'(tbl_mem[addr]);
            for (int w_idx = 0; w_idx < WORDS_PER_ENTRY; w_idx = w_idx + 1) begin
              @(negedge clk);
              tbl_wr_en       = 1'b1;
              tbl_wr_sel      = TBL_SEL_W'(tsel);
              tbl_wr_addr     = ADDR_W'(addr);
              tbl_wr_word_idx = WORD_IDX_W'(w_idx);
              tbl_wr_data     = padded[w_idx * 32 +: 32];
            end
          end
          tsel = tsel + 1;
        end
      end
      @(negedge clk);
      tbl_wr_en       = 1'b0;
      tbl_wr_sel      = '0;
      tbl_wr_addr     = '0;
      tbl_wr_word_idx = '0;
      tbl_wr_data     = '0;
    end
  endtask

  task automatic check_state_against_exp(input int step_idx);
    begin
      for (int j = 0; j < NUM_LIMBS; j = j + 1) begin
        @(negedge clk);
        state_rd_idx = LIMB_IDX_W'(j);
        @(posedge clk);
        #1;
        if (state_rd_data !== exp_mem[((step_idx - 1) * NUM_LIMBS) + j]) begin
          $display(
              "ERROR step=%0d limb=%0d: got 0x%05x expected 0x%05x",
              step_idx,
              j,
              state_rd_data,
              exp_mem[((step_idx - 1) * NUM_LIMBS) + j]
          );
          err_count = err_count + 1;
        end
      end
    end
  endtask

  task automatic pulse_soft_reset();
    begin
      @(negedge clk);
      soft_reset = 1'b1;
      @(posedge clk);
      @(negedge clk);
      soft_reset = 1'b0;
      #1;
      if (state !== STATE_IDLE) begin
        $display("ERROR: expected STATE_IDLE after soft_reset, got %0d", state);
        err_count = err_count + 1;
      end
    end
  endtask

  initial begin
    int last_done_cyc;
    int iter_seen;

    err_count       = 0;
    rst_n           = 1'b0;
    start           = 1'b0;
    pause_req       = 1'b0;
    resume          = 1'b0;
    soft_reset      = 1'b0;
    target_iter     = 64'd0;
    chkpt_interval  = 64'd0;
    state_wr_en     = 1'b0;
    state_wr_idx    = '0;
    state_wr_data   = '0;
    state_rd_idx    = '0;
    tbl_wr_en       = 1'b0;
    tbl_wr_sel      = '0;
    tbl_wr_addr     = '0;
    tbl_wr_word_idx = '0;
    tbl_wr_data     = '0;

    $readmemh($sformatf("%s/initial_state.hex", VEC_DIR), init_mem);
    $readmemh($sformatf("%s/expected_states.hex", VEC_DIR), exp_mem);
    $readmemh($sformatf("%s/adversarial_expected.hex", VEC_DIR), adv_mem);

    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    if (!TABLE_ROM_MODE) begin
      $display("[TB] Streaming runtime reduction tables (%0d tables)...", NUM_TABLES);
      load_runtime_tables();
    end else begin
      $display("[TB] Using compile-time ROM reduction tables (%0d tables)...", NUM_TABLES);
    end

    // -------------------------------------------------------------------------
    // Scenario 1: Sequential squaring for NUM_STEPS iterations
    // -------------------------------------------------------------------------
    $display("[TB] Scenario 1: Running %0d sequential squarings (N=%0d, M=%0d, c=%0d)...",
             NUM_STEPS, MOD_BITS, FOLD_FACTOR, TABLE_CHUNK_W);
    load_initial_state();
    @(negedge clk);
    target_iter    = 64'(NUM_STEPS);
    chkpt_interval = 64'd0;
    start          = 1'b1;
    @(posedge clk);
    last_done_cyc = cyc_count;
    @(negedge clk);
    start = 1'b0;

    iter_seen = 0;
    while (iter_seen < NUM_STEPS) begin
      @(posedge clk);
      #1;
      if (iter_done_pulse) begin
        int expected_delta;
        iter_seen = iter_seen + 1;
        expected_delta = (iter_seen == 1) ? (CYC_PER_ITER + 1) : CYC_PER_ITER;
        if ((cyc_count - last_done_cyc) != expected_delta) begin
          $display("ERROR iter=%0d: cycle delta=%0d expected=%0d",
                   iter_seen, cyc_count - last_done_cyc, expected_delta);
          err_count = err_count + 1;
        end
        last_done_cyc = cyc_count;
        if (int'(curr_iter) != iter_seen) begin
          $display("ERROR curr_iter=%0d expected=%0d", curr_iter, iter_seen);
          err_count = err_count + 1;
        end
        check_state_against_exp(iter_seen);
      end
    end

    #1;
    if (state !== STATE_DONE) begin
      $display("ERROR: expected STATE_DONE after %0d iterations, got %0d", NUM_STEPS, state);
      err_count = err_count + 1;
    end

    // -------------------------------------------------------------------------
    // Scenario 2: Auto-checkpoint pause at iter 3 + readback + resume to iter 6
    // -------------------------------------------------------------------------
    if (NUM_STEPS >= 6) begin
      $display("[TB] Scenario 2: Checkpoint auto-pause at iter 3 and resume to iter 6...");
      pulse_soft_reset();
      load_initial_state();
      @(negedge clk);
      target_iter    = 64'd6;
      chkpt_interval = 64'd3;
      start          = 1'b1;
      @(posedge clk);
      @(negedge clk);
      start = 1'b0;

      while (state !== STATE_PAUSED) begin
        @(posedge clk);
        #1;
      end
      if (curr_iter !== 64'd3) begin
        $display("ERROR checkpoint pause: curr_iter=%0d expected=3", curr_iter);
        err_count = err_count + 1;
      end
      check_state_against_exp(3);

      @(negedge clk);
      resume = 1'b1;
      @(posedge clk);
      @(negedge clk);
      resume = 1'b0;

      while (state !== STATE_DONE) begin
        @(posedge clk);
        #1;
      end
      if (curr_iter !== 64'd6) begin
        $display("ERROR after resume: curr_iter=%0d expected=6", curr_iter);
        err_count = err_count + 1;
      end
      check_state_against_exp(6);
    end

    // -------------------------------------------------------------------------
    // Scenario 3: Adversarial all-limb_max input (17'h1FFFF) single-step check
    // -------------------------------------------------------------------------
    $display("[TB] Scenario 3: Adversarial all-limb_max input contraction check...");
    pulse_soft_reset();
    load_all_max_state();
    @(negedge clk);
    target_iter    = 64'd1;
    chkpt_interval = 64'd0;
    start          = 1'b1;
    @(posedge clk);
    @(negedge clk);
    start = 1'b0;

    while (state !== STATE_DONE) begin
      @(posedge clk);
      #1;
    end
    for (int j = 0; j < NUM_LIMBS; j = j + 1) begin
      @(negedge clk);
      state_rd_idx = LIMB_IDX_W'(j);
      @(posedge clk);
      #1;
      if (state_rd_data !== adv_mem[j]) begin
        $display("ERROR adversarial limb=%0d: got 0x%05x expected 0x%05x",
                 j, state_rd_data, adv_mem[j]);
        err_count = err_count + 1;
      end
    end

    if (err_count == 0) begin
      $display("[TB] ALL TESTS PASSED (0 errors)");
      $finish;
    end else begin
      $display("[TB] FAILED with %0d error(s)", err_count);
      $fatal(1, "Testbench failed");
    end
  end

endmodule
