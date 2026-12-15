`timescale 1ns/1ps
// Shared SystemVerilog package for the fpga-csail2019 modular squaring solver.

package csail2019_pkg;

  typedef enum logic [1:0] {
    STATE_IDLE   = 2'd0,
    STATE_RUN    = 2'd1,
    STATE_PAUSED = 2'd2,
    STATE_DONE   = 2'd3
  } solver_state_e;

  // Default architectural parameters targeting AWS EC2 F2 (XCVU47P).
  localparam int DEFAULT_MOD_BITS       = 3072;
  localparam int DEFAULT_LIMB_W         = 16;
  localparam int DEFAULT_REDUNDANT_BITS = 1;
  localparam int DEFAULT_FOLD_FACTOR    = 6;
  localparam int DEFAULT_TABLE_CHUNK_W  = 9;

  function automatic int clog2_safe(input int val);
    int v;
    int res;
    begin
      if (val <= 1) begin
        return 1;
      end
      v   = val - 1;
      res = 0;
      while (v > 0) begin
        v   = v >> 1;
        res = res + 1;
      end
      return res;
    end
  endfunction

  function automatic int num_chunks_for_limb(input int limb_bits, input int table_chunk_w);
    return (limb_bits + table_chunk_w - 1) / table_chunk_w;
  endfunction

  function automatic int chunk_offset(input int table_chunk_w, input int chunk_idx);
    return chunk_idx * table_chunk_w;
  endfunction

  function automatic int chunk_width(
      input int limb_bits,
      input int table_chunk_w,
      input int chunk_idx
  );
    int rem;
    begin
      rem = limb_bits - (chunk_idx * table_chunk_w);
      if (rem >= table_chunk_w) begin
        return table_chunk_w;
      end
      return (rem > 0) ? rem : 1;
    end
  endfunction

  // Number of (i, j) pairs with 0 <= i <= j < n_limbs and i + j == k.
  function automatic int col_pair_count(input int n_limbs, input int k);
    int i_min;
    int i_max;
    begin
      i_min = (k > (n_limbs - 1)) ? (k - (n_limbs - 1)) : 0;
      i_max = k / 2;
      if (i_max < i_min) begin
        return 0;
      end
      return i_max - i_min + 1;
    end
  endfunction

  // Minimum i index for pairs (i, k - i) with 0 <= i <= j < n_limbs.
  function automatic int col_pair_imin(input int n_limbs, input int k);
    return (k > (n_limbs - 1)) ? (k - (n_limbs - 1)) : 0;
  endfunction

  // Tight multiplier count for paired tile u across all M squarer slices.
  function automatic int tile_dsp_count(input int base_limbs, input int window_limbs, input int u);
    begin
      if (((window_limbs % 2) == 0) && ((base_limbs % 2) == 0)) begin
        return ((u % 2) == 0) ? ((base_limbs / 2) + 2) : ((base_limbs / 2) + 1);
      end
      return (base_limbs / 2) + 2;
    end
  endfunction

  function automatic int max_tile_dsp_count(input int base_limbs);
    return (base_limbs / 2) + 2;
  endfunction

endpackage
