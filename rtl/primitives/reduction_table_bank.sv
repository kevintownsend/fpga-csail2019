`timescale 1ns/1ps
// Shared Horner lookup table bank packed into True Dual-Port (TDP) memory banks.
// Packs SLOTS_PER_BANK = 2 * READ_PHASES tables into each single-clock TDP bank.
// Latency: 2 cycles (rd_en -> internal array register, oreg_en -> output register).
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
    input  logic                                    rst_n,
    // Runtime write port (active when TABLE_ROM_MODE == 0)
    input  logic                                    wr_en,
    input  logic [TBL_SEL_W-1:0]                    wr_sel,
    input  logic [ADDR_W-1:0]                       wr_addr,
    input  logic [WORD_IDX_W-1:0]                   wr_word_idx,
    input  logic [31:0]                             wr_data,
    // Multi-phase 2-cycle synchronous TDP read port (per-SLR replicated control)
    input  logic                                    rd_en_slr0,
    input  logic                                    rd_en_slr1,
    input  logic                                    rd_en_slr2,
    input  logic                                    oreg_en_slr0,
    input  logic                                    oreg_en_slr1,
    input  logic                                    oreg_en_slr2,
    input  logic [PHASE_W-1:0]                      rd_phase_slr0,
    input  logic [PHASE_W-1:0]                      rd_phase_slr1,
    input  logic [PHASE_W-1:0]                      rd_phase_slr2,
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
  localparam int STAGE_BITS     = WORDS_PER_ENTRY * 32;
  localparam int NUM_SLICES     = (MOD_BITS + 71) / 72;
  localparam int SLICE_SLR0_END = (NUM_SLICES == 43) ? 15 : ((NUM_SLICES >= 3) ? ((NUM_SLICES + 2) / 3) : 1);
  localparam int SLICE_SLR1_END = (NUM_SLICES == 43) ? 29 : ((NUM_SLICES >= 3) ? (((2 * NUM_SLICES) + 1) / 3) : NUM_SLICES);
  localparam bit USE_ULTRA      = (MOD_BITS >= 1024);

  logic [STAGE_BITS-1:0] wr_stage_q;
  logic [STAGE_BITS-1:0] wr_stage_next;
  logic                  commit_en;
  logic [MOD_BITS-1:0]   commit_data;

  generate
    if (!TABLE_ROM_MODE) begin : gen_wr_stage
      always_comb begin
        wr_stage_next = wr_stage_q;
        for (int w_i = 0; w_i < WORDS_PER_ENTRY; w_i = w_i + 1) begin
          if (wr_word_idx == WORD_IDX_W'(w_i)) begin
            wr_stage_next[w_i * 32 +: 32] = wr_data;
          end
        end
        commit_en   = wr_en && (wr_word_idx == WORD_IDX_W'(WORDS_PER_ENTRY - 1));
        commit_data = wr_stage_next[MOD_BITS-1:0];
      end

      always_ff @(posedge clk) begin
        if (!rst_n) begin
          wr_stage_q <= '0;
        end else if (wr_en) begin
          wr_stage_q <= wr_stage_next;
        end
      end
    end else begin : gen_no_wr_stage
      logic _unused_wr;
      assign _unused_wr = &{1'b0, rst_n, wr_en, wr_sel, wr_addr, wr_word_idx, wr_data};
      assign wr_stage_q    = '0;
      assign wr_stage_next = '0;
      assign commit_en     = 1'b0;
      assign commit_data   = '0;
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
      logic                                    wr_bank_en;
      logic [BANK_ADDR_W-1:0]                  wr_bank_addr;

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

      always_comb begin
        logic [SLOT_W-1:0] wr_slot;
        wr_bank_en = 1'b0;
        wr_slot    = '0;
        for (int s = 0; s < SLOTS_PER_BANK; s = s + 1) begin
          if (((BANK_START + s) < NUM_TABLES) && commit_en &&
              (wr_sel == TBL_SEL_W'(BANK_START + s))) begin
            wr_bank_en = 1'b1;
            wr_slot    = SLOT_W'(s);
          end
        end
        wr_bank_addr = {wr_slot, wr_addr};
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

        assign _unused_slr_rom = &{1'b0, rd_en_slr0, rd_en_slr2, oreg_en_slr0, oreg_en_slr2,
                                   rd_phase_slr0, rd_phase_slr2, vp_limbs_slr0, vp_limbs_slr2};
        assign rd_addr_a_rom   = cand_addr_a_slr1[rd_phase_slr1];
        assign rd_addr_b_rom   = cand_addr_b_slr1[rd_phase_slr1];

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
          if (rd_en_slr1) begin
            rom_reg_a <= mem[rd_addr_a_rom];
          end
          if (oreg_en_slr1) begin
            port_a_out[g_b] <= rom_reg_a;
          end
        end

        always_ff @(posedge clk) begin
          if (rd_en_slr1) begin
            rom_reg_b <= mem[rd_addr_b_rom];
          end
          if (oreg_en_slr1) begin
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
        logic                   ena_bank_slr0;
        logic                   ena_bank_slr1;
        logic                   ena_bank_slr2;
        logic [BANK_ADDR_W-1:0] addra_bank_slr0;
        logic [BANK_ADDR_W-1:0] addra_bank_slr1;
        logic [BANK_ADDR_W-1:0] addra_bank_slr2;

        assign rd_addr_a_slr0  = cand_addr_a_slr0[rd_phase_slr0];
        assign rd_addr_a_slr1  = cand_addr_a_slr1[rd_phase_slr1];
        assign rd_addr_a_slr2  = cand_addr_a_slr2[rd_phase_slr2];
        assign rd_addr_b_slr0  = cand_addr_b_slr0[rd_phase_slr0];
        assign rd_addr_b_slr1  = cand_addr_b_slr1[rd_phase_slr1];
        assign rd_addr_b_slr2  = cand_addr_b_slr2[rd_phase_slr2];

        assign ena_bank_slr0   = wr_bank_en || rd_en_slr0;
        assign ena_bank_slr1   = wr_bank_en || rd_en_slr1;
        assign ena_bank_slr2   = wr_bank_en || rd_en_slr2;
        assign addra_bank_slr0 = wr_bank_en ? wr_bank_addr : rd_addr_a_slr0;
        assign addra_bank_slr1 = wr_bank_en ? wr_bank_addr : rd_addr_a_slr1;
        assign addra_bank_slr2 = wr_bank_en ? wr_bank_addr : rd_addr_a_slr2;

        // Slice MOD_BITS into 72-bit native URAM288/RAMB36E2 width slices.
        for (g_s = 0; g_s < NUM_SLICES; g_s = g_s + 1) begin : gen_slice
          localparam int SLICE_OFF = g_s * 72;
          localparam int SLICE_W   = ((SLICE_OFF + 72) <= MOD_BITS) ? 72 : (MOD_BITS - SLICE_OFF);

          logic                   sl_ena;
          logic [BANK_ADDR_W-1:0] sl_addra;
          logic                   sl_regcea;
          logic                   sl_enb;
          logic [BANK_ADDR_W-1:0] sl_addrb;
          logic                   sl_regceb;

          if (g_s < SLICE_SLR0_END) begin : gen_ctrl_slr0
            assign sl_ena    = ena_bank_slr0;
            assign sl_addra  = addra_bank_slr0;
            assign sl_regcea = oreg_en_slr0;
            assign sl_enb    = rd_en_slr0;
            assign sl_addrb  = rd_addr_b_slr0;
            assign sl_regceb = oreg_en_slr0;
          end else if (g_s < SLICE_SLR1_END) begin : gen_ctrl_slr1
            assign sl_ena    = ena_bank_slr1;
            assign sl_addra  = addra_bank_slr1;
            assign sl_regcea = oreg_en_slr1;
            assign sl_enb    = rd_en_slr1;
            assign sl_addrb  = rd_addr_b_slr1;
            assign sl_regceb = oreg_en_slr1;
          end else begin : gen_ctrl_slr2
            assign sl_ena    = ena_bank_slr2;
            assign sl_addra  = addra_bank_slr2;
            assign sl_regcea = oreg_en_slr2;
            assign sl_enb    = rd_en_slr2;
            assign sl_addrb  = rd_addr_b_slr2;
            assign sl_regceb = oreg_en_slr2;
          end

          tdp_ram_slice #(
              .DATA_W    (SLICE_W),
              .DEPTH     (BANK_DEPTH),
              .ADDR_W    (BANK_ADDR_W),
              .USE_ULTRA (USE_ULTRA)
          ) u_slice (
              .clk    (clk),
              .ena    (sl_ena),
              .wea    (wr_bank_en),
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
