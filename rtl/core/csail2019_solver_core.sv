`timescale 1ns/1ps
// Top-level portable CSAIL 2019 multi-cycle modular squaring solver core.
// Executes one modular squaring every (2 * FOLD_FACTOR + 1) clock cycles.
module csail2019_solver_core #(
    parameter int    MOD_BITS        = csail2019_pkg::DEFAULT_MOD_BITS,
    parameter int    LIMB_W          = csail2019_pkg::DEFAULT_LIMB_W,
    parameter int    REDUNDANT_BITS  = csail2019_pkg::DEFAULT_REDUNDANT_BITS,
    parameter int    FOLD_FACTOR     = csail2019_pkg::DEFAULT_FOLD_FACTOR,
    parameter int    TABLE_CHUNK_W   = csail2019_pkg::DEFAULT_TABLE_CHUNK_W,
    parameter bit    TABLE_ROM_MODE  = 1'b0,
    parameter string MEM_DIR         = ".",
    parameter int    BASE_LIMBS      = MOD_BITS / LIMB_W,
    parameter int    NUM_LIMBS       = BASE_LIMBS + 1,
    parameter int    LIMB_BITS       = LIMB_W + REDUNDANT_BITS,
    parameter int    WINDOW_LIMBS    = BASE_LIMBS / FOLD_FACTOR,
    parameter int    REDUCE_LIMBS    = WINDOW_LIMBS + 3,
    parameter int    NUM_CHUNKS      = csail2019_pkg::num_chunks_for_limb(LIMB_BITS, TABLE_CHUNK_W),
    parameter int    NUM_TABLES      = REDUCE_LIMBS * NUM_CHUNKS,
    parameter int    TBL_SEL_W       = csail2019_pkg::clog2_safe(NUM_TABLES),
    parameter int    ADDR_W          = TABLE_CHUNK_W,
    parameter int    WORDS_PER_ENTRY = (MOD_BITS + 31) / 32,
    parameter int    WORD_IDX_W      = csail2019_pkg::clog2_safe(WORDS_PER_ENTRY),
    parameter int    LIMB_IDX_W      = csail2019_pkg::clog2_safe(NUM_LIMBS)
) (
    input  logic                        clk,
    input  logic                        rst_n,
    // Control pulses & configuration
    input  logic                        start,
    input  logic                        pause_req,
    input  logic                        resume,
    input  logic                        soft_reset,
    input  logic [63:0]                 target_iter,
    input  logic [63:0]                 chkpt_interval,
    // State limb register bank access (RW in IDLE, RO in PAUSED/DONE)
    input  logic                        state_wr_en,
    input  logic [LIMB_IDX_W-1:0]       state_wr_idx,
    input  logic [LIMB_BITS-1:0]        state_wr_data,
    input  logic [LIMB_IDX_W-1:0]       state_rd_idx,
    output logic [LIMB_BITS-1:0]        state_rd_data,
    // Runtime reduction table loader (used when TABLE_ROM_MODE == 0)
    input  logic                        tbl_wr_en,
    input  logic [TBL_SEL_W-1:0]        tbl_wr_sel,
    input  logic [ADDR_W-1:0]           tbl_wr_addr,
    input  logic [WORD_IDX_W-1:0]       tbl_wr_word_idx,
    input  logic [31:0]                 tbl_wr_data,
    // Status outputs
    output csail2019_pkg::solver_state_e state,
    output logic [63:0]                 curr_iter,
    output logic                        iter_done_pulse
);

  import csail2019_pkg::*;

  localparam int S_LIMB_W   = LIMB_W + 2;
  localparam int SLICE_W    = clog2_safe(FOLD_FACTOR);
  localparam int D0_W       = clog2_safe(BASE_LIMBS);
  localparam int STEP_MAX   = 2 * FOLD_FACTOR;
  localparam int STEP_W     = clog2_safe(STEP_MAX + 1);
  localparam int LO_IDX_W   = clog2_safe(WINDOW_LIMBS + 2);

  solver_state_e                          fsm_state_q;
  logic [STEP_W-1:0]                      step_q;
  logic [63:0]                            curr_iter_q;
  logic [63:0]                            chkpt_rem_q;
  logic                                   iter_done_q;

  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]    state_q;
  logic [BASE_LIMBS-1:0][S_LIMB_W-1:0]    x_lo_q;
  logic [BASE_LIMBS-1:0][S_LIMB_W-1:0]    x_lo_next;
  logic [1:0][S_LIMB_W-1:0]               lo_spill_q;

  logic                                   sq_en;
  logic [SLICE_W-1:0]                     sq_slice_m;
  logic [D0_W-1:0]                        sq_d0_q;
  logic [REDUCE_LIMBS-1:0][S_LIMB_W-1:0]  sq_hi_q;
  logic [WINDOW_LIMBS+1:0][S_LIMB_W-1:0]  sq_lo_q;

  logic                                   red_rd_en;
  logic                                   red_acc_en;
  logic                                   red_acc_clr;
  logic                                   red_is_last;
  logic                                   x_lo_acc_en;
  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]    red_acc_q;
  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]    red_next_acc;

  assign state           = fsm_state_q;
  assign curr_iter       = curr_iter_q;
  assign iter_done_pulse = iter_done_q;
  assign state_rd_data   = (int'(state_rd_idx) < NUM_LIMBS) ? state_q[state_rd_idx] : '0;

  //Unused read port signal warning suppression when red_acc_q is observed internally.
  logic _unused_acc_q;
  assign _unused_acc_q = &{1'b0, red_acc_q[0][0]};

  squarer_slice #(
      .BASE_LIMBS     (BASE_LIMBS),
      .LIMB_W         (LIMB_W),
      .REDUNDANT_BITS (REDUNDANT_BITS),
      .FOLD_FACTOR    (FOLD_FACTOR),
      .NUM_LIMBS      (NUM_LIMBS),
      .LIMB_BITS      (LIMB_BITS),
      .WINDOW_LIMBS   (WINDOW_LIMBS),
      .REDUCE_LIMBS   (REDUCE_LIMBS),
      .S_LIMB_W       (S_LIMB_W),
      .SLICE_W        (SLICE_W),
      .D0_W           (D0_W)
  ) u_squarer (
      .clk        (clk),
      .rst_n      (rst_n),
      .en         (sq_en),
      .slice_m    (sq_slice_m),
      .limbs_in   (state_q),
      .d0_q       (sq_d0_q),
      .hi_limbs_q (sq_hi_q),
      .lo_limbs_q (sq_lo_q)
  );

  horner_reducer #(
      .MOD_BITS        (MOD_BITS),
      .LIMB_W          (LIMB_W),
      .REDUNDANT_BITS  (REDUNDANT_BITS),
      .FOLD_FACTOR     (FOLD_FACTOR),
      .TABLE_CHUNK_W   (TABLE_CHUNK_W),
      .TABLE_ROM_MODE  (TABLE_ROM_MODE),
      .MEM_DIR         (MEM_DIR),
      .BASE_LIMBS      (BASE_LIMBS),
      .NUM_LIMBS       (NUM_LIMBS),
      .LIMB_BITS       (LIMB_BITS),
      .WINDOW_LIMBS    (WINDOW_LIMBS),
      .REDUCE_LIMBS    (REDUCE_LIMBS),
      .S_LIMB_W        (S_LIMB_W),
      .NUM_CHUNKS      (NUM_CHUNKS),
      .NUM_TABLES      (NUM_TABLES),
      .TBL_SEL_W       (TBL_SEL_W),
      .ADDR_W          (ADDR_W),
      .WORDS_PER_ENTRY (WORDS_PER_ENTRY),
      .WORD_IDX_W      (WORD_IDX_W)
  ) u_reducer (
      .clk             (clk),
      .rst_n           (rst_n),
      .rd_en           (red_rd_en),
      .acc_en          (red_acc_en),
      .acc_clr         (red_acc_clr),
      .is_last         (red_is_last),
      .hi_limbs        (sq_hi_q),
      .lo_spill        (lo_spill_q),
      .x_lo            (x_lo_q),
      .tbl_wr_en       (tbl_wr_en && (fsm_state_q == STATE_IDLE)),
      .tbl_wr_sel      (tbl_wr_sel),
      .tbl_wr_addr     (tbl_wr_addr),
      .tbl_wr_word_idx (tbl_wr_word_idx),
      .tbl_wr_data     (tbl_wr_data),
      .acc_q           (red_acc_q),
      .next_acc_comb   (red_next_acc)
  );

  // Schedule decoder for the (2 * FOLD_FACTOR + 1)-cycle squaring loop.
  always_comb begin
    int step_i;
    int m_idx;

    step_i      = int'(step_q);
    m_idx       = 0;
    sq_en       = 1'b0;
    sq_slice_m  = '0;
    red_rd_en   = 1'b0;
    red_acc_en  = 1'b0;
    red_acc_clr = 1'b0;
    red_is_last = 1'b0;
    x_lo_acc_en = 1'b0;

    if (soft_reset) begin
      red_acc_clr = 1'b1;
    end else if ((fsm_state_q == STATE_IDLE || fsm_state_q == STATE_DONE) && start) begin
      red_acc_clr = 1'b1;
    end else if (fsm_state_q == STATE_RUN) begin
      if (step_i == 0) begin
        sq_en      = 1'b1;
        sq_slice_m = '0;
      end else if (step_i[0] == 1'b1) begin
        // Odd cycles: 2*m + 1 -> R_m_RD and accumulate L_m into x_lo_q / lo_spill_q.
        m_idx       = (step_i - 1) >> 1;
        red_rd_en   = 1'b1;
        red_is_last = (m_idx == (FOLD_FACTOR - 1));
        x_lo_acc_en = 1'b1;
      end else begin
        // Even cycles > 0: 2*m + 2 -> R_m_ACC and overlapped S_{m+1}.
        m_idx = (step_i - 2) >> 1;
        if (m_idx < (FOLD_FACTOR - 1)) begin
          red_acc_en = 1'b1;
          sq_en      = 1'b1;
          sq_slice_m = SLICE_W'(m_idx + 1);
        end else begin
          // Final cycle of iteration (step == 2*M): clear accumulator for next iteration.
          red_acc_clr = 1'b1;
        end
      end
    end
  end

  // Accumulate sq_lo_q at window offset sq_d0_q into x_lo_next.
  always_comb begin
    int offset_j;

    x_lo_next = x_lo_q;
    for (int j = 0; j < BASE_LIMBS; j = j + 1) begin
      offset_j = j - int'(sq_d0_q);
      if ((offset_j >= 0) && (offset_j < (WINDOW_LIMBS + 2))) begin
        x_lo_next[j] = x_lo_q[j] + sq_lo_q[offset_j[LO_IDX_W-1:0]];
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fsm_state_q <= STATE_IDLE;
      step_q      <= '0;
      curr_iter_q <= 64'd0;
      chkpt_rem_q <= 64'd0;
      iter_done_q <= 1'b0;
      state_q     <= '0;
      x_lo_q      <= '0;
      lo_spill_q  <= '0;
    end else if (soft_reset) begin
      fsm_state_q <= STATE_IDLE;
      step_q      <= '0;
      curr_iter_q <= 64'd0;
      chkpt_rem_q <= 64'd0;
      iter_done_q <= 1'b0;
      x_lo_q      <= '0;
      lo_spill_q  <= '0;
    end else begin
      iter_done_q <= 1'b0;

      case (fsm_state_q)
        STATE_IDLE: begin
          if (state_wr_en && (int'(state_wr_idx) < NUM_LIMBS)) begin
            state_q[state_wr_idx] <= state_wr_data;
          end
          if (start) begin
            curr_iter_q <= 64'd0;
            chkpt_rem_q <= chkpt_interval;
            x_lo_q      <= '0;
            lo_spill_q  <= '0;
            step_q      <= '0;
            if (target_iter == 64'd0) begin
              fsm_state_q <= STATE_DONE;
            end else begin
              fsm_state_q <= STATE_RUN;
            end
          end
        end

        STATE_RUN: begin
          if (x_lo_acc_en) begin
            x_lo_q <= x_lo_next;
            if (sq_d0_q == D0_W'(BASE_LIMBS - WINDOW_LIMBS)) begin
              lo_spill_q[0] <= lo_spill_q[0] + sq_lo_q[WINDOW_LIMBS];
              lo_spill_q[1] <= lo_spill_q[1] + sq_lo_q[WINDOW_LIMBS + 1];
            end
          end

          if (step_q == STEP_W'(STEP_MAX)) begin
            // Complete iteration: latch final reduced limbs into state_q and reset window accumulators.
            state_q     <= red_next_acc;
            x_lo_q      <= '0;
            lo_spill_q  <= '0;
            curr_iter_q <= curr_iter_q + 64'd1;
            iter_done_q <= 1'b1;
            step_q      <= '0;

            if ((curr_iter_q + 64'd1) >= target_iter) begin
              fsm_state_q <= STATE_DONE;
            end else if (pause_req || ((chkpt_interval != 64'd0) && (chkpt_rem_q <= 64'd1))) begin
              fsm_state_q <= STATE_PAUSED;
              chkpt_rem_q <= chkpt_interval;
            end else if (chkpt_interval != 64'd0) begin
              chkpt_rem_q <= chkpt_rem_q - 64'd1;
            end
          end else begin
            step_q <= step_q + STEP_W'(1);
          end
        end

        STATE_PAUSED: begin
          if (resume) begin
            step_q      <= '0;
            x_lo_q      <= '0;
            lo_spill_q  <= '0;
            chkpt_rem_q <= chkpt_interval;
            fsm_state_q <= STATE_RUN;
          end
        end

        STATE_DONE: begin
          if (start) begin
            curr_iter_q <= 64'd0;
            chkpt_rem_q <= chkpt_interval;
            x_lo_q      <= '0;
            lo_spill_q  <= '0;
            step_q      <= '0;
            if (target_iter == 64'd0) begin
              fsm_state_q <= STATE_DONE;
            end else begin
              fsm_state_q <= STATE_RUN;
            end
          end
        end

        default: begin
          fsm_state_q <= STATE_IDLE;
        end
      endcase
    end
  end

endmodule
