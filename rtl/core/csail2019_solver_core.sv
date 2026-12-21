`timescale 1ns/1ps
// Top-level portable CSAIL 2019 multi-cycle modular squaring solver core.
// Executes one modular squaring every FOLD_FACTOR * (READ_PHASES + 4) + 4 clock cycles.
module csail2019_solver_core #(
    parameter int    MOD_BITS        = csail2019_pkg::DEFAULT_MOD_BITS,
    parameter int    LIMB_W          = csail2019_pkg::DEFAULT_LIMB_W,
    parameter int    REDUNDANT_BITS  = csail2019_pkg::DEFAULT_REDUNDANT_BITS,
    parameter int    FOLD_FACTOR     = csail2019_pkg::DEFAULT_FOLD_FACTOR,
    parameter int    TABLE_CHUNK_W   = csail2019_pkg::DEFAULT_TABLE_CHUNK_W,
    parameter int    READ_PHASES     = csail2019_pkg::DEFAULT_READ_PHASES,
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
    input  logic                         clk,
    input  logic                         rst_n,
    // Control pulses & configuration
    input  logic                         start,
    input  logic                         pause_req,
    input  logic                         resume,
    input  logic                         soft_reset,
    input  logic [63:0]                  target_iter,
    input  logic [63:0]                  chkpt_interval,
    // State limb register bank access (RW in IDLE, RO in PAUSED/DONE)
    input  logic                         state_wr_en,
    input  logic [LIMB_IDX_W-1:0]        state_wr_idx,
    input  logic [LIMB_BITS-1:0]         state_wr_data,
    input  logic [LIMB_IDX_W-1:0]        state_rd_idx,
    output logic [LIMB_BITS-1:0]         state_rd_data,
    // Runtime reduction table loader (used when TABLE_ROM_MODE == 0)
    input  logic                         tbl_wr_en,
    input  logic [TBL_SEL_W-1:0]         tbl_wr_sel,
    input  logic [ADDR_W-1:0]            tbl_wr_addr,
    input  logic [WORD_IDX_W-1:0]        tbl_wr_word_idx,
    input  logic [31:0]                  tbl_wr_data,
    // Status outputs
    output csail2019_pkg::solver_state_e state,
    output logic [63:0]                  curr_iter,
    output logic                         iter_done_pulse
);

  import csail2019_pkg::*;

  typedef enum logic [2:0] {
    PH_S0_0   = 3'd0,
    PH_S0_1   = 3'd1,
    PH_S0_2   = 3'd2,
    PH_S0_3   = 3'd3,
    PH_HORNER = 3'd4
  } iter_phase_e;

  localparam int S_LIMB_W = LIMB_W + 2;
  localparam int SLICE_W  = clog2_safe(FOLD_FACTOR);
  localparam int PHASE_W  = clog2_safe(READ_PHASES);
  localparam int SUB_W    = clog2_safe(READ_PHASES + 4);
  localparam int D0_W     = clog2_safe(BASE_LIMBS);
  localparam int LO_IDX_W = clog2_safe(WINDOW_LIMBS + 2);

  solver_state_e                          fsm_state_q;
  iter_phase_e                            iter_phase_q;
  logic [SLICE_W-1:0]                     m_q;
  logic [SUB_W-1:0]                       sub_q;
  logic [63:0]                            curr_iter_q;
  logic [63:0]                            chkpt_rem_q;
  logic                                   iter_done_q;

  (* equivalent_register_removal = "no" *)
  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]    state_slr0_q;
  (* equivalent_register_removal = "no" *)
  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]    state_slr1_q;
  (* equivalent_register_removal = "no" *)
  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]    state_slr2_q;
  logic [BASE_LIMBS-1:0][S_LIMB_W-1:0]    x_lo_q;
  logic [BASE_LIMBS-1:0][S_LIMB_W-1:0]    x_lo_next;
  logic [1:0][S_LIMB_W-1:0]               lo_spill_q;

  logic                                   sq_slice_m_load;
  logic [SLICE_W-1:0]                     sq_slice_m_next;
  logic                                   sq_en_s1_pre;
  logic                                   sq_en_s3;
  logic [D0_W-1:0]                        sq_d0_q;
  logic [REDUCE_LIMBS-1:0][S_LIMB_W-1:0]  sq_hi_q;
  logic [WINDOW_LIMBS+1:0][S_LIMB_W-1:0]  sq_lo_q;

  logic                                   red_rd_en;
  logic                                   red_oreg_en;
  logic [PHASE_W-1:0]                     red_rd_phase;
  logic                                   red_sum_s1_en;
  logic [PHASE_W-1:0]                     red_sum_s1_phase;
  logic                                   red_acc_sum_en;
  logic [PHASE_W-1:0]                     red_acc_phase;
  logic                                   red_acc_norm_en;
  logic                                   red_acc_clr;
  logic                                   red_is_last;
  logic                                   x_lo_acc_en;
  logic                                   iter_complete;
  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]    red_acc_q;
  logic [NUM_LIMBS-1:0][LIMB_BITS-1:0]    red_next_acc;

  assign state           = fsm_state_q;
  assign curr_iter       = curr_iter_q;
  assign iter_done_pulse = iter_done_q;
  assign state_rd_data   = (int'(state_rd_idx) < NUM_LIMBS) ? state_slr1_q[state_rd_idx] : '0;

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
      .clk           (clk),
      .rst_n         (rst_n),
      .slice_m_load  (sq_slice_m_load),
      .slice_m_next  (sq_slice_m_next),
      .en_s1_pre     (sq_en_s1_pre),
      .en_s3         (sq_en_s3),
      .limbs_in_slr0 (state_slr0_q),
      .limbs_in_slr1 (state_slr1_q),
      .limbs_in_slr2 (state_slr2_q),
      .d0_q          (sq_d0_q),
      .hi_limbs_q    (sq_hi_q),
      .lo_limbs_q    (sq_lo_q)
  );

  horner_reducer #(
      .MOD_BITS        (MOD_BITS),
      .LIMB_W          (LIMB_W),
      .REDUNDANT_BITS  (REDUNDANT_BITS),
      .FOLD_FACTOR     (FOLD_FACTOR),
      .TABLE_CHUNK_W   (TABLE_CHUNK_W),
      .READ_PHASES     (READ_PHASES),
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
      .oreg_en         (red_oreg_en),
      .rd_phase        (red_rd_phase),
      .sum_s1_en       (red_sum_s1_en),
      .sum_s1_phase    (red_sum_s1_phase),
      .acc_sum_en      (red_acc_sum_en),
      .acc_phase       (red_acc_phase),
      .acc_norm_en     (red_acc_norm_en),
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

  // Schedule decoder for the (FOLD_FACTOR * (READ_PHASES + 4) + 4)-cycle loop.
  // Intentionally decoupled from external `start` and `soft_reset` to prevent
  // host-control nets from feeding combinational datapath cones across SLRs.
  always_comb begin
    logic [SUB_W-1:0] s1_sub;
    logic [SUB_W-1:0] acc_sub;

    s1_sub           = '0;
    acc_sub          = '0;
    sq_slice_m_load  = 1'b0;
    sq_slice_m_next  = '0;
    sq_en_s1_pre     = 1'b0;
    sq_en_s3         = 1'b0;
    red_rd_en        = 1'b0;
    red_oreg_en      = 1'b0;
    red_rd_phase     = '0;
    red_sum_s1_en    = 1'b0;
    red_sum_s1_phase = '0;
    red_acc_sum_en   = 1'b0;
    red_acc_phase    = '0;
    red_acc_norm_en  = 1'b0;
    red_acc_clr      = 1'b0;
    red_is_last      = 1'b0;
    x_lo_acc_en      = 1'b0;
    iter_complete    = 1'b0;

    if (fsm_state_q != STATE_RUN) begin
      red_acc_clr     = 1'b1;
      sq_slice_m_load = 1'b1;
      sq_slice_m_next = '0;
    end else begin
      case (iter_phase_q)
        PH_S0_0: begin
          sq_en_s1_pre = 1'b1;
          red_acc_clr  = 1'b1;
        end

        PH_S0_1: begin
        end

        PH_S0_2: begin
        end

        PH_S0_3: begin
          sq_en_s3 = 1'b1;
        end

        PH_HORNER: begin
          red_is_last = (m_q == SLICE_W'(FOLD_FACTOR - 1));

          if (sub_q == '0) begin
            sq_slice_m_load = 1'b1;
            sq_slice_m_next = red_is_last ? '0 : (m_q + SLICE_W'(1));
          end

          if (sub_q < SUB_W'(READ_PHASES)) begin
            red_rd_en    = 1'b1;
            red_rd_phase = sub_q[PHASE_W-1:0];
            if (sub_q == '0) begin
              x_lo_acc_en = 1'b1;
            end
          end

          if ((sub_q >= SUB_W'(1)) && (sub_q <= SUB_W'(READ_PHASES))) begin
            red_oreg_en = 1'b1;
          end

          if ((sub_q >= SUB_W'(2)) && (sub_q <= SUB_W'(READ_PHASES + 1))) begin
            s1_sub           = sub_q - SUB_W'(2);
            red_sum_s1_en    = 1'b1;
            red_sum_s1_phase = s1_sub[PHASE_W-1:0];
          end

          if ((sub_q >= SUB_W'(3)) && (sub_q <= SUB_W'(READ_PHASES + 2))) begin
            acc_sub        = sub_q - SUB_W'(3);
            red_acc_sum_en = 1'b1;
            red_acc_phase  = acc_sub[PHASE_W-1:0];
          end

          if (sub_q == SUB_W'(READ_PHASES + 3)) begin
            if (red_is_last) begin
              red_acc_clr   = 1'b1;
              iter_complete = 1'b1;
            end else begin
              red_acc_norm_en = 1'b1;
            end
          end

          // Overlapped next squarer slice m_q + 1 (per-tile pipeline shifts en_s1_pre by 1/2 cycles).
          if (!red_is_last) begin
            if (sub_q == SUB_W'(READ_PHASES)) begin
              sq_en_s1_pre = 1'b1;
            end
            if (sub_q == SUB_W'(READ_PHASES + 3)) begin
              sq_en_s3 = 1'b1;
            end
          end
        end

        default: begin
        end
      endcase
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

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fsm_state_q  <= STATE_IDLE;
      iter_phase_q <= PH_S0_0;
      m_q          <= '0;
      sub_q        <= '0;
      curr_iter_q  <= 64'd0;
      chkpt_rem_q  <= 64'd0;
      iter_done_q  <= 1'b0;
      state_slr0_q <= '0;
      state_slr1_q <= '0;
      state_slr2_q <= '0;
      x_lo_q       <= '0;
      lo_spill_q   <= '0;
    end else if (soft_reset) begin
      fsm_state_q  <= STATE_IDLE;
      iter_phase_q <= PH_S0_0;
      m_q          <= '0;
      sub_q        <= '0;
      curr_iter_q  <= 64'd0;
      chkpt_rem_q  <= 64'd0;
      iter_done_q  <= 1'b0;
      x_lo_q       <= '0;
      lo_spill_q   <= '0;
    end else begin
      iter_done_q <= 1'b0;

      case (fsm_state_q)
        STATE_IDLE: begin
          if (state_wr_en && (int'(state_wr_idx) < NUM_LIMBS)) begin
            state_slr0_q[state_wr_idx] <= state_wr_data;
            state_slr1_q[state_wr_idx] <= state_wr_data;
            state_slr2_q[state_wr_idx] <= state_wr_data;
          end
          if (start) begin
            curr_iter_q  <= 64'd0;
            chkpt_rem_q  <= chkpt_interval;
            x_lo_q       <= '0;
            lo_spill_q   <= '0;
            iter_phase_q <= PH_S0_0;
            m_q          <= '0;
            sub_q        <= '0;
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

          case (iter_phase_q)
            PH_S0_0: begin
              iter_phase_q <= PH_S0_1;
            end

            PH_S0_1: begin
              iter_phase_q <= PH_S0_2;
            end

            PH_S0_2: begin
              iter_phase_q <= PH_S0_3;
            end

            PH_S0_3: begin
              iter_phase_q <= PH_HORNER;
              m_q          <= '0;
              sub_q        <= '0;
            end

            PH_HORNER: begin
              if (iter_complete) begin
                state_slr0_q <= red_next_acc;
                state_slr1_q <= red_next_acc;
                state_slr2_q <= red_next_acc;
                x_lo_q       <= '0;
                lo_spill_q   <= '0;
                curr_iter_q  <= curr_iter_q + 64'd1;
                iter_done_q  <= 1'b1;
                iter_phase_q <= PH_S0_0;
                m_q          <= '0;
                sub_q        <= '0;

                if ((curr_iter_q + 64'd1) >= target_iter) begin
                  fsm_state_q <= STATE_DONE;
                end else if (pause_req || ((chkpt_interval != 64'd0) && (chkpt_rem_q <= 64'd1))) begin
                  fsm_state_q <= STATE_PAUSED;
                  chkpt_rem_q <= chkpt_interval;
                end else if (chkpt_interval != 64'd0) begin
                  chkpt_rem_q <= chkpt_rem_q - 64'd1;
                end
              end else if (sub_q == SUB_W'(READ_PHASES + 3)) begin
                sub_q <= '0;
                m_q   <= m_q + SLICE_W'(1);
              end else begin
                sub_q <= sub_q + SUB_W'(1);
              end
            end

            default: begin
              iter_phase_q <= PH_S0_0;
            end
          endcase
        end

        STATE_PAUSED: begin
          if (resume) begin
            iter_phase_q <= PH_S0_0;
            m_q          <= '0;
            sub_q        <= '0;
            x_lo_q       <= '0;
            lo_spill_q   <= '0;
            chkpt_rem_q  <= chkpt_interval;
            fsm_state_q  <= STATE_RUN;
          end
        end

        STATE_DONE: begin
          if (start) begin
            curr_iter_q  <= 64'd0;
            chkpt_rem_q  <= chkpt_interval;
            x_lo_q       <= '0;
            lo_spill_q   <= '0;
            iter_phase_q <= PH_S0_0;
            m_q          <= '0;
            sub_q        <= '0;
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
