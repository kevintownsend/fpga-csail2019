`timescale 1ns/1ps
// Shared Horner lookup table bank packed into True Dual-Port (TDP) memory banks.
// Packs SLOTS_PER_BANK = 2 * READ_PHASES tables into each single-clock TDP bank.
// Latency: 2 cycles (rd_en -> internal array register, oreg_en -> output register).
// Runtime write path is pipelined per SLR (Stage W1 command FFs + slice-aligned wr_stage_slr*_q
// + Stage W2 pre-decoded bank commit enables/addresses) to eliminate cross-SLR write routing.
module reduction_table_bank #(
    parameter int    MOD_BITS        = 3072,
    parameter int    LIMB_BITS       = 17,
    parameter int    REDUCE_LIMBS    = 35,
    parameter int    TABLE_CHUNK_W   = 9,
    parameter int    READ_PHASES     = 1,
    parameter bit    TABLE_ROM_MODE  = 1'b0,
    parameter string MEM_DIR         = ".",
    parameter int    NUM_CHUNKS      = csail2019_pkg::num_chunks_for_limb(LIMB_BITS, TABLE_CHUNK_W),
    parameter int    NUM_TABLES      = REDUCE_LIMBS * NUM_CHUNKS,
    parameter int    NUM_BANKS       = csail2019_pkg::num_table_banks(NUM_TABLES, READ_PHASES),
    parameter int    PHASE_W         = csail2019_pkg::clog2_safe(READ_PHASES),
    parameter int    TBL_SEL_W       = csail2019_pkg::clog2_safe(NUM_TABLES),
    parameter int    ADDR_W          = TABLE_CHUNK_W,
    parameter int    WORDS_PER_ENTRY = (MOD_BITS + 31) / 32,
    parameter int    WORD_IDX_W      = csail2019_pkg::clog2_safe(WORDS_PER_ENTRY)
) (
    input  logic                                    clk,
    input  logic                                    rst_n_slr0,
    input  logic                                    rst_n_slr1,
    input  logic                                    rst_n_slr2,
    // Runtime write port (active when TABLE_ROM_MODE == 0)
    input  logic                                    wr_en,
    input  logic [TBL_SEL_W-1:0]                    wr_sel,
    input  logic [ADDR_W-1:0]                       wr_addr,
    input  logic [WORD_IDX_W-1:0]                   wr_word_idx,
    input  logic [31:0]                             wr_data,
    // Multi-phase 2-cycle synchronous TDP read port (per-bank per-SLR replicated control)
    input  logic [NUM_BANKS-1:0]                    rd_en_slr0,
    input  logic [NUM_BANKS-1:0]                    rd_en_slr1,
    input  logic [NUM_BANKS-1:0]                    rd_en_slr2,
    input  logic [NUM_BANKS-1:0]                    oreg_en_slr0,
    input  logic [NUM_BANKS-1:0]                    oreg_en_slr1,
    input  logic [NUM_BANKS-1:0]                    oreg_en_slr2,
    input  logic [NUM_BANKS-1:0][PHASE_W-1:0]       rd_phase_slr0,
    input  logic [NUM_BANKS-1:0][PHASE_W-1:0]       rd_phase_slr1,
    input  logic [NUM_BANKS-1:0][PHASE_W-1:0]       rd_phase_slr2,
    input  logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0]  vp_limbs_slr0,
    input  logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0]  vp_limbs_slr1,
    input  logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0]  vp_limbs_slr2,
    output logic [NUM_BANKS-1:0][MOD_BITS-1:0]      port_a_out,
    output logic [NUM_BANKS-1:0][MOD_BITS-1:0]      port_b_out
);

  import csail2019_pkg::*;

  localparam int SLOTS_PER_BANK = 2 * READ_PHASES;
  localparam int SLOT_DEPTH     = 1 << TABLE_CHUNK_W;
  localparam int BANK_DEPTH     = SLOTS_PER_BANK * SLOT_DEPTH;
  localparam int SLOT_W         = clog2_safe(SLOTS_PER_BANK);
  localparam int BANK_ADDR_W    = SLOT_W + TABLE_CHUNK_W;
  localparam int NUM_SLICES     = (MOD_BITS + 71) / 72;
  localparam int SLICE_SLR0_END = (NUM_SLICES == 43) ? 14 : ((NUM_SLICES >= 3) ? ((NUM_SLICES + 2) / 3) : 1);
  localparam int SLICE_SLR1_END = (NUM_SLICES == 43) ? 28 : ((NUM_SLICES >= 3) ? (((2 * NUM_SLICES) + 1) / 3) : NUM_SLICES);
  localparam int SLR0_LO        = 0;
  localparam int SLR0_HI        = ((SLICE_SLR0_END * 72) < MOD_BITS) ? (SLICE_SLR0_END * 72) : MOD_BITS;
  localparam int SLR1_LO        = SLR0_HI;
  localparam int SLR1_HI        = ((SLICE_SLR1_END * 72) < MOD_BITS) ? (SLICE_SLR1_END * 72) : MOD_BITS;
  localparam int SLR2_LO        = SLR1_HI;
  localparam int SLR2_HI        = MOD_BITS;
  localparam bit USE_ULTRA      = (MOD_BITS >= 1024);

  logic [MOD_BITS-1:0]                 commit_data;
  logic [NUM_BANKS-1:0]                commit_bank_en_slr0_q;
  logic [NUM_BANKS-1:0]                commit_bank_en_slr1_q;
  logic [NUM_BANKS-1:0]                commit_bank_en_slr2_q;
  logic [BANK_ADDR_W-1:0]              commit_bank_addr_slr0_q;
  logic [BANK_ADDR_W-1:0]              commit_bank_addr_slr1_q;
  logic [BANK_ADDR_W-1:0]              commit_bank_addr_slr2_q;

  generate
    if (!TABLE_ROM_MODE) begin : gen_wr_stage
      // Stage W1: Per-SLR write command registers (resetless payload, local rst_n on wr_en).
      (* equivalent_register_removal = "no" *) logic                  wr_en_slr0_q;
      (* equivalent_register_removal = "no" *) logic                  wr_en_slr1_q;
      (* equivalent_register_removal = "no" *) logic                  wr_en_slr2_q;
      (* equivalent_register_removal = "no" *) logic [TBL_SEL_W-1:0]  wr_sel_slr0_q;
      (* equivalent_register_removal = "no" *) logic [TBL_SEL_W-1:0]  wr_sel_slr1_q;
      (* equivalent_register_removal = "no" *) logic [TBL_SEL_W-1:0]  wr_sel_slr2_q;
      (* equivalent_register_removal = "no" *) logic [ADDR_W-1:0]     wr_addr_slr0_q;
      (* equivalent_register_removal = "no" *) logic [ADDR_W-1:0]     wr_addr_slr1_q;
      (* equivalent_register_removal = "no" *) logic [ADDR_W-1:0]     wr_addr_slr2_q;
      (* equivalent_register_removal = "no" *) logic [WORD_IDX_W-1:0] wr_word_idx_slr0_q;
      (* equivalent_register_removal = "no" *) logic [WORD_IDX_W-1:0] wr_word_idx_slr1_q;
      (* equivalent_register_removal = "no" *) logic [WORD_IDX_W-1:0] wr_word_idx_slr2_q;
      (* equivalent_register_removal = "no" *) logic [31:0]           wr_data_slr0_q;
      (* equivalent_register_removal = "no" *) logic [31:0]           wr_data_slr1_q;
      (* equivalent_register_removal = "no" *) logic [31:0]           wr_data_slr2_q;

      always_ff @(posedge clk) begin
        if (!rst_n_slr0) begin
          wr_en_slr0_q <= 1'b0;
        end else begin
          wr_en_slr0_q <= wr_en;
        end
        wr_sel_slr0_q      <= wr_sel;
        wr_addr_slr0_q     <= wr_addr;
        wr_word_idx_slr0_q <= wr_word_idx;
        wr_data_slr0_q     <= wr_data;
      end

      always_ff @(posedge clk) begin
        if (!rst_n_slr1) begin
          wr_en_slr1_q <= 1'b0;
        end else begin
          wr_en_slr1_q <= wr_en;
        end
        wr_sel_slr1_q      <= wr_sel;
        wr_addr_slr1_q     <= wr_addr;
        wr_word_idx_slr1_q <= wr_word_idx;
        wr_data_slr1_q     <= wr_data;
      end

      always_ff @(posedge clk) begin
        if (!rst_n_slr2) begin
          wr_en_slr2_q <= 1'b0;
        end else begin
          wr_en_slr2_q <= wr_en;
        end
        wr_sel_slr2_q      <= wr_sel;
        wr_addr_slr2_q     <= wr_addr;
        wr_word_idx_slr2_q <= wr_word_idx;
        wr_data_slr2_q     <= wr_data;
      end

      // Slice-aligned per-SLR staging registers (resetless, per-word CE <= 32 FFs, 0 cross-SLR DIN_A).
      if (SLR0_HI > SLR0_LO) begin : gen_stage_slr0
        logic [(SLR0_HI-SLR0_LO)-1:0] wr_stage_slr0_q;
        always_ff @(posedge clk) begin
          for (int b = 0; b < (SLR0_HI - SLR0_LO); b = b + 1) begin
            if (wr_en_slr0_q && (wr_word_idx_slr0_q == WORD_IDX_W'((SLR0_LO + b) / 32))) begin
              wr_stage_slr0_q[b] <= wr_data_slr0_q[(SLR0_LO + b) % 32];
            end
          end
        end
        assign commit_data[SLR0_HI-1:SLR0_LO] = wr_stage_slr0_q;
      end

      if (SLR1_HI > SLR1_LO) begin : gen_stage_slr1
        logic [(SLR1_HI-SLR1_LO)-1:0] wr_stage_slr1_q;
        always_ff @(posedge clk) begin
          for (int b = 0; b < (SLR1_HI - SLR1_LO); b = b + 1) begin
            if (wr_en_slr1_q && (wr_word_idx_slr1_q == WORD_IDX_W'((SLR1_LO + b) / 32))) begin
              wr_stage_slr1_q[b] <= wr_data_slr1_q[(SLR1_LO + b) % 32];
            end
          end
        end
        assign commit_data[SLR1_HI-1:SLR1_LO] = wr_stage_slr1_q;
      end

      if (SLR2_HI > SLR2_LO) begin : gen_stage_slr2
        logic [(SLR2_HI-SLR2_LO)-1:0] wr_stage_slr2_q;
        always_ff @(posedge clk) begin
          for (int b = 0; b < (SLR2_HI - SLR2_LO); b = b + 1) begin
            if (wr_en_slr2_q && (wr_word_idx_slr2_q == WORD_IDX_W'((SLR2_LO + b) / 32))) begin
              wr_stage_slr2_q[b] <= wr_data_slr2_q[(SLR2_LO + b) % 32];
            end
          end
        end
        assign commit_data[SLR2_HI-1:SLR2_LO] = wr_stage_slr2_q;
      end

      // Stage W2: Per-SLR pre-decoded commit bank enables & addresses (direct into URAM wea/ena/addra).
      always_ff @(posedge clk) begin
        if (!rst_n_slr0) begin
          commit_bank_en_slr0_q <= '0;
        end else begin
          commit_bank_en_slr0_q <= '0;
          if (wr_en_slr0_q && (wr_word_idx_slr0_q == WORD_IDX_W'(WORDS_PER_ENTRY - 1))) begin
            for (int b_i = 0; b_i < NUM_BANKS; b_i = b_i + 1) begin
              for (int s = 0; s < SLOTS_PER_BANK; s = s + 1) begin
                if ((((b_i * SLOTS_PER_BANK) + s) < NUM_TABLES) &&
                    (wr_sel_slr0_q == TBL_SEL_W'((b_i * SLOTS_PER_BANK) + s))) begin
                  commit_bank_en_slr0_q[b_i] <= 1'b1;
                  commit_bank_addr_slr0_q    <= {SLOT_W'(s), wr_addr_slr0_q};
                end
              end
            end
          end
        end
      end

      always_ff @(posedge clk) begin
        if (!rst_n_slr1) begin
          commit_bank_en_slr1_q <= '0;
        end else begin
          commit_bank_en_slr1_q <= '0;
          if (wr_en_slr1_q && (wr_word_idx_slr1_q == WORD_IDX_W'(WORDS_PER_ENTRY - 1))) begin
            for (int b_i = 0; b_i < NUM_BANKS; b_i = b_i + 1) begin
              for (int s = 0; s < SLOTS_PER_BANK; s = s + 1) begin
                if ((((b_i * SLOTS_PER_BANK) + s) < NUM_TABLES) &&
                    (wr_sel_slr1_q == TBL_SEL_W'((b_i * SLOTS_PER_BANK) + s))) begin
                  commit_bank_en_slr1_q[b_i] <= 1'b1;
                  commit_bank_addr_slr1_q    <= {SLOT_W'(s), wr_addr_slr1_q};
                end
              end
            end
          end
        end
      end

      always_ff @(posedge clk) begin
        if (!rst_n_slr2) begin
          commit_bank_en_slr2_q <= '0;
        end else begin
          commit_bank_en_slr2_q <= '0;
          if (wr_en_slr2_q && (wr_word_idx_slr2_q == WORD_IDX_W'(WORDS_PER_ENTRY - 1))) begin
            for (int b_i = 0; b_i < NUM_BANKS; b_i = b_i + 1) begin
              for (int s = 0; s < SLOTS_PER_BANK; s = s + 1) begin
                if ((((b_i * SLOTS_PER_BANK) + s) < NUM_TABLES) &&
                    (wr_sel_slr2_q == TBL_SEL_W'((b_i * SLOTS_PER_BANK) + s))) begin
                  commit_bank_en_slr2_q[b_i] <= 1'b1;
                  commit_bank_addr_slr2_q    <= {SLOT_W'(s), wr_addr_slr2_q};
                end
              end
            end
          end
        end
      end
    end else begin : gen_no_wr_stage
      logic _unused_wr;
      assign _unused_wr = &{1'b0, rst_n_slr0, rst_n_slr1, rst_n_slr2,
                            wr_en, wr_sel, wr_addr, wr_word_idx, wr_data};
      assign commit_data             = '0;
      assign commit_bank_en_slr0_q   = '0;
      assign commit_bank_en_slr1_q   = '0;
      assign commit_bank_en_slr2_q   = '0;
      assign commit_bank_addr_slr0_q = '0;
      assign commit_bank_addr_slr1_q = '0;
      assign commit_bank_addr_slr2_q = '0;
    end
  endgenerate

  // Flatten per-(u, p) chunk slices per SLR into NUM_TABLES zero-padded TABLE_CHUNK_W addresses.
  logic [NUM_TABLES-1:0][TABLE_CHUNK_W-1:0] tbl_rd_addr_slr0;
  logic [NUM_TABLES-1:0][TABLE_CHUNK_W-1:0] tbl_rd_addr_slr1;
  logic [NUM_TABLES-1:0][TABLE_CHUNK_W-1:0] tbl_rd_addr_slr2;

  genvar g_u;
  genvar g_p;
  generate
    for (g_u = 0; g_u < REDUCE_LIMBS; g_u = g_u + 1) begin : gen_u
      for (g_p = 0; g_p < NUM_CHUNKS; g_p = g_p + 1) begin : gen_p
        localparam int COFF    = chunk_offset(TABLE_CHUNK_W, g_p);
        localparam int CW      = chunk_width(LIMB_BITS, TABLE_CHUNK_W, g_p);
        localparam int TBL_IDX = (g_u * NUM_CHUNKS) + g_p;

        assign tbl_rd_addr_slr0[TBL_IDX] = TABLE_CHUNK_W'(vp_limbs_slr0[g_u][COFF +: CW]);
        assign tbl_rd_addr_slr1[TBL_IDX] = TABLE_CHUNK_W'(vp_limbs_slr1[g_u][COFF +: CW]);
        assign tbl_rd_addr_slr2[TBL_IDX] = TABLE_CHUNK_W'(vp_limbs_slr2[g_u][COFF +: CW]);
      end
    end
  endgenerate

  // Instantiate NUM_BANKS single-clock True Dual-Port banks.
  genvar g_b;
  genvar g_ph;
  genvar g_s;
  generate
    for (g_b = 0; g_b < NUM_BANKS; g_b = g_b + 1) begin : gen_bank
      localparam int BANK_START = g_b * SLOTS_PER_BANK;

      logic [READ_PHASES-1:0][BANK_ADDR_W-1:0] cand_addr_a_slr0;
      logic [READ_PHASES-1:0][BANK_ADDR_W-1:0] cand_addr_a_slr1;
      logic [READ_PHASES-1:0][BANK_ADDR_W-1:0] cand_addr_a_slr2;
      logic [READ_PHASES-1:0][BANK_ADDR_W-1:0] cand_addr_b_slr0;
      logic [READ_PHASES-1:0][BANK_ADDR_W-1:0] cand_addr_b_slr1;
      logic [READ_PHASES-1:0][BANK_ADDR_W-1:0] cand_addr_b_slr2;

      for (g_ph = 0; g_ph < READ_PHASES; g_ph = g_ph + 1) begin : gen_ph_addr
        localparam int SLOT_A = 2 * g_ph;
        localparam int SLOT_B = (2 * g_ph) + 1;
        localparam int TBL_A  = BANK_START + SLOT_A;
        localparam int TBL_B  = BANK_START + SLOT_B;

        if (TBL_A < NUM_TABLES) begin : gen_pa_hit
          assign cand_addr_a_slr0[g_ph] = {SLOT_W'(SLOT_A), tbl_rd_addr_slr0[TBL_A]};
          assign cand_addr_a_slr1[g_ph] = {SLOT_W'(SLOT_A), tbl_rd_addr_slr1[TBL_A]};
          assign cand_addr_a_slr2[g_ph] = {SLOT_W'(SLOT_A), tbl_rd_addr_slr2[TBL_A]};
        end else begin : gen_pa_zero
          assign cand_addr_a_slr0[g_ph] = '0;
          assign cand_addr_a_slr1[g_ph] = '0;
          assign cand_addr_a_slr2[g_ph] = '0;
        end

        if (TBL_B < NUM_TABLES) begin : gen_pb_hit
          assign cand_addr_b_slr0[g_ph] = {SLOT_W'(SLOT_B), tbl_rd_addr_slr0[TBL_B]};
          assign cand_addr_b_slr1[g_ph] = {SLOT_W'(SLOT_B), tbl_rd_addr_slr1[TBL_B]};
          assign cand_addr_b_slr2[g_ph] = {SLOT_W'(SLOT_B), tbl_rd_addr_slr2[TBL_B]};
        end else begin : gen_pb_zero
          assign cand_addr_b_slr0[g_ph] = '0;
          assign cand_addr_b_slr1[g_ph] = '0;
          assign cand_addr_b_slr2[g_ph] = '0;
        end
      end

      if (TABLE_ROM_MODE) begin : gen_rom
        // BRAM ROM mode (UltraRAM does not support initial contents).
        (* rom_style = "block" *)
        logic [MOD_BITS-1:0]    mem [0:BANK_DEPTH-1];
        logic [MOD_BITS-1:0]    rom_reg_a;
        logic [MOD_BITS-1:0]    rom_reg_b;
        logic [BANK_ADDR_W-1:0] rd_addr_a_rom;
        logic [BANK_ADDR_W-1:0] rd_addr_b_rom;
        logic                   _unused_slr_rom;

        assign _unused_slr_rom = &{1'b0,
                                   rd_en_slr0[g_b], rd_en_slr2[g_b],
                                   oreg_en_slr0[g_b], oreg_en_slr2[g_b],
                                   rd_phase_slr0[g_b], rd_phase_slr2[g_b],
                                   commit_bank_en_slr0_q[g_b], commit_bank_en_slr1_q[g_b], commit_bank_en_slr2_q[g_b],
                                   commit_bank_addr_slr0_q, commit_bank_addr_slr1_q, commit_bank_addr_slr2_q,
                                   commit_data,
                                   vp_limbs_slr0, vp_limbs_slr2};
        assign rd_addr_a_rom   = cand_addr_a_slr1[rd_phase_slr1[g_b]];
        assign rd_addr_b_rom   = cand_addr_b_slr1[rd_phase_slr1[g_b]];

        initial begin
          logic [MOD_BITS-1:0] slot_tmp [0:SLOT_DEPTH-1];
          int t_idx;
          int u_idx;
          int p_idx;
          for (int s = 0; s < SLOTS_PER_BANK; s = s + 1) begin
            t_idx = BANK_START + s;
            for (int a = 0; a < SLOT_DEPTH; a = a + 1) begin
              slot_tmp[a] = '0;
            end
            if (t_idx < NUM_TABLES) begin
              u_idx = t_idx / NUM_CHUNKS;
              p_idx = t_idx % NUM_CHUNKS;
              $readmemh($sformatf("%s/table_u%03d_p%0d.mem", MEM_DIR, u_idx, p_idx), slot_tmp);
            end
            for (int a = 0; a < SLOT_DEPTH; a = a + 1) begin
              mem[(s * SLOT_DEPTH) + a] = slot_tmp[a];
            end
          end
        end

        always_ff @(posedge clk) begin
          if (rd_en_slr1[g_b]) begin
            rom_reg_a <= mem[rd_addr_a_rom];
          end
          if (oreg_en_slr1[g_b]) begin
            port_a_out[g_b] <= rom_reg_a;
          end
        end

        always_ff @(posedge clk) begin
          if (rd_en_slr1[g_b]) begin
            rom_reg_b <= mem[rd_addr_b_rom];
          end
          if (oreg_en_slr1[g_b]) begin
            port_b_out[g_b] <= rom_reg_b;
          end
        end
      end else begin : gen_ram
        logic [BANK_ADDR_W-1:0] rd_addr_a_slr0;
        logic [BANK_ADDR_W-1:0] rd_addr_a_slr1;
        logic [BANK_ADDR_W-1:0] rd_addr_a_slr2;
        logic [BANK_ADDR_W-1:0] rd_addr_b_slr0;
        logic [BANK_ADDR_W-1:0] rd_addr_b_slr1;
        logic [BANK_ADDR_W-1:0] rd_addr_b_slr2;
        logic                   wea_bank_slr0;
        logic                   wea_bank_slr1;
        logic                   wea_bank_slr2;
        logic                   ena_bank_slr0;
        logic                   ena_bank_slr1;
        logic                   ena_bank_slr2;
        logic [BANK_ADDR_W-1:0] addra_bank_slr0;
        logic [BANK_ADDR_W-1:0] addra_bank_slr1;
        logic [BANK_ADDR_W-1:0] addra_bank_slr2;

        assign rd_addr_a_slr0  = cand_addr_a_slr0[rd_phase_slr0[g_b]];
        assign rd_addr_a_slr1  = cand_addr_a_slr1[rd_phase_slr1[g_b]];
        assign rd_addr_a_slr2  = cand_addr_a_slr2[rd_phase_slr2[g_b]];
        assign rd_addr_b_slr0  = cand_addr_b_slr0[rd_phase_slr0[g_b]];
        assign rd_addr_b_slr1  = cand_addr_b_slr1[rd_phase_slr1[g_b]];
        assign rd_addr_b_slr2  = cand_addr_b_slr2[rd_phase_slr2[g_b]];

        assign wea_bank_slr0   = commit_bank_en_slr0_q[g_b];
        assign wea_bank_slr1   = commit_bank_en_slr1_q[g_b];
        assign wea_bank_slr2   = commit_bank_en_slr2_q[g_b];
        assign ena_bank_slr0   = wea_bank_slr0 || rd_en_slr0[g_b];
        assign ena_bank_slr1   = wea_bank_slr1 || rd_en_slr1[g_b];
        assign ena_bank_slr2   = wea_bank_slr2 || rd_en_slr2[g_b];
        assign addra_bank_slr0 = wea_bank_slr0 ? commit_bank_addr_slr0_q : rd_addr_a_slr0;
        assign addra_bank_slr1 = wea_bank_slr1 ? commit_bank_addr_slr1_q : rd_addr_a_slr1;
        assign addra_bank_slr2 = wea_bank_slr2 ? commit_bank_addr_slr2_q : rd_addr_a_slr2;

        // Slice MOD_BITS into 72-bit native URAM288/RAMB36E2 width slices.
        for (g_s = 0; g_s < NUM_SLICES; g_s = g_s + 1) begin : gen_slice
          localparam int SLICE_OFF = g_s * 72;
          localparam int SLICE_W   = ((SLICE_OFF + 72) <= MOD_BITS) ? 72 : (MOD_BITS - SLICE_OFF);

          logic                   sl_wea;
          logic                   sl_ena;
          logic [BANK_ADDR_W-1:0] sl_addra;
          logic                   sl_regcea;
          logic                   sl_enb;
          logic [BANK_ADDR_W-1:0] sl_addrb;
          logic                   sl_regceb;

          if (g_s < SLICE_SLR0_END) begin : gen_ctrl_slr0
            assign sl_wea    = wea_bank_slr0;
            assign sl_ena    = ena_bank_slr0;
            assign sl_addra  = addra_bank_slr0;
            assign sl_regcea = oreg_en_slr0[g_b];
            assign sl_enb    = rd_en_slr0[g_b];
            assign sl_addrb  = rd_addr_b_slr0;
            assign sl_regceb = oreg_en_slr0[g_b];
          end else if (g_s < SLICE_SLR1_END) begin : gen_ctrl_slr1
            assign sl_wea    = wea_bank_slr1;
            assign sl_ena    = ena_bank_slr1;
            assign sl_addra  = addra_bank_slr1;
            assign sl_regcea = oreg_en_slr1[g_b];
            assign sl_enb    = rd_en_slr1[g_b];
            assign sl_addrb  = rd_addr_b_slr1;
            assign sl_regceb = oreg_en_slr1[g_b];
          end else begin : gen_ctrl_slr2
            assign sl_wea    = wea_bank_slr2;
            assign sl_ena    = ena_bank_slr2;
            assign sl_addra  = addra_bank_slr2;
            assign sl_regcea = oreg_en_slr2[g_b];
            assign sl_enb    = rd_en_slr2[g_b];
            assign sl_addrb  = rd_addr_b_slr2;
            assign sl_regceb = oreg_en_slr2[g_b];
          end

          tdp_ram_slice #(
              .DATA_W    (SLICE_W),
              .DEPTH     (BANK_DEPTH),
              .ADDR_W    (BANK_ADDR_W),
              .USE_ULTRA (USE_ULTRA)
          ) u_slice (
              .clk    (clk),
              .ena    (sl_ena),
              .wea    (sl_wea),
              .addra  (sl_addra),
              .dina   (commit_data[SLICE_OFF +: SLICE_W]),
              .regcea (sl_regcea),
              .douta  (port_a_out[g_b][SLICE_OFF +: SLICE_W]),
              .enb    (sl_enb),
              .addrb  (sl_addrb),
              .regceb (sl_regceb),
              .doutb  (port_b_out[g_b][SLICE_OFF +: SLICE_W])
          );
        end
      end
    end
  endgenerate

endmodule
