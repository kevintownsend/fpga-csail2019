`timescale 1ns/1ps
// Shared Horner lookup table bank for modular reduction.
// Supports runtime-loadable memory (TABLE_ROM_MODE=0) and $readmemh ROM (TABLE_ROM_MODE=1).
module reduction_table_bank #(
    parameter int    MOD_BITS       = 3072,
    parameter int    LIMB_BITS      = 17,
    parameter int    REDUCE_LIMBS   = 35,
    parameter int    TABLE_CHUNK_W  = 9,
    parameter bit    TABLE_ROM_MODE = 1'b0,
    parameter string MEM_DIR        = ".",
    parameter int    NUM_CHUNKS     = csail2019_pkg::num_chunks_for_limb(LIMB_BITS, TABLE_CHUNK_W),
    parameter int    NUM_TABLES     = REDUCE_LIMBS * NUM_CHUNKS,
    parameter int    TBL_SEL_W      = csail2019_pkg::clog2_safe(NUM_TABLES),
    parameter int    ADDR_W         = TABLE_CHUNK_W,
    parameter int    WORDS_PER_ENTRY = (MOD_BITS + 31) / 32,
    parameter int    WORD_IDX_W     = csail2019_pkg::clog2_safe(WORDS_PER_ENTRY)
) (
    input  logic                                    clk,
    input  logic                                    rst_n,
    // Runtime write port (active when TABLE_ROM_MODE == 0)
    input  logic                                    wr_en,
    input  logic [TBL_SEL_W-1:0]                    wr_sel,
    input  logic [ADDR_W-1:0]                       wr_addr,
    input  logic [WORD_IDX_W-1:0]                   wr_word_idx,
    input  logic [31:0]                             wr_data,
    // Synchronous 1-cycle read port
    input  logic                                    rd_en,
    input  logic [REDUCE_LIMBS-1:0][LIMB_BITS-1:0]  vp_limbs,
    output logic [NUM_TABLES-1:0][MOD_BITS-1:0]     table_out
);

  import csail2019_pkg::*;

  localparam int STAGE_BITS = WORDS_PER_ENTRY * 32;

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

      always_ff @(posedge clk or negedge rst_n) begin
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

  genvar g_u;
  genvar g_p;
  generate
    for (g_u = 0; g_u < REDUCE_LIMBS; g_u = g_u + 1) begin : gen_u
      for (g_p = 0; g_p < NUM_CHUNKS; g_p = g_p + 1) begin : gen_p
        localparam int COFF    = chunk_offset(TABLE_CHUNK_W, g_p);
        localparam int CW      = chunk_width(LIMB_BITS, TABLE_CHUNK_W, g_p);
        localparam int DEPTH   = 1 << CW;
        localparam int TBL_IDX = (g_u * NUM_CHUNKS) + g_p;

        logic [CW-1:0] rd_addr;
        assign rd_addr = vp_limbs[g_u][COFF +: CW];

        if (TABLE_ROM_MODE) begin : gen_rom
          if (MOD_BITS >= 1024) begin : gen_uram_rom
            (* rom_style = "ultra" *)
            logic [MOD_BITS-1:0] mem [0:DEPTH-1];

            initial begin
              $readmemh($sformatf("%s/table_u%03d_p%0d.mem", MEM_DIR, g_u, g_p), mem);
            end

            always_ff @(posedge clk) begin
              if (rd_en) begin
                table_out[TBL_IDX] <= mem[rd_addr];
              end
            end
          end else begin : gen_bram_rom
            (* rom_style = "auto" *)
            logic [MOD_BITS-1:0] mem [0:DEPTH-1];

            initial begin
              $readmemh($sformatf("%s/table_u%03d_p%0d.mem", MEM_DIR, g_u, g_p), mem);
            end

            always_ff @(posedge clk) begin
              if (rd_en) begin
                table_out[TBL_IDX] <= mem[rd_addr];
              end
            end
          end
        end else begin : gen_ram
          if (MOD_BITS >= 1024) begin : gen_uram_ram
            (* ram_style = "ultra" *)
            logic [MOD_BITS-1:0] mem [0:DEPTH-1];

            always_ff @(posedge clk) begin
              if (commit_en && (wr_sel == TBL_SEL_W'(TBL_IDX))) begin
                mem[wr_addr[CW-1:0]] <= commit_data;
              end
              if (rd_en) begin
                table_out[TBL_IDX] <= mem[rd_addr];
              end
            end
          end else begin : gen_bram_ram
            (* ram_style = "block" *)
            logic [MOD_BITS-1:0] mem [0:DEPTH-1];

            always_ff @(posedge clk) begin
              if (commit_en && (wr_sel == TBL_SEL_W'(TBL_IDX))) begin
                mem[wr_addr[CW-1:0]] <= commit_data;
              end
              if (rd_en) begin
                table_out[TBL_IDX] <= mem[rd_addr];
              end
            end
          end
        end
      end
    end
  endgenerate

endmodule
