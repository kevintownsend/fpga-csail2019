# RTL (`rtl/`)

Portable, synthesizable SystemVerilog RTL for the CSAIL 2019 multi-cycle modular squaring solver, decoupled from AWS F2 Shell wrappers.

## Module Hierarchy & Files

- `include/`
  - [`csail2019_pkg.sv`](include/csail2019_pkg.sv) — `solver_state_e`, default CSAIL 2019 parameters (`MOD_BITS=3072`, `LIMB_W=16`, `REDUNDANT_BITS=1`, `FOLD_FACTOR=6`, `TABLE_CHUNK_W=9`, `READ_PHASES=1`), and pure constant geometry/DSP-pairing functions.
- `primitives/`
  - [`limb_mul_dsp48.sv`](primitives/limb_mul_dsp48.sv) — 17-bit unsigned redundant-limb multiplier (`dbl ? 2 : 1`) mapped 1:1 to an AMD `DSP48E2` slice (`(* use_dsp = "yes" *)`), supporting combinational or `PREG`-registered operation.
  - [`col_compressor.sv`](primitives/col_compressor.sv) — Parameterized column adder tree with optional 2-stage synchronous pipeline (`PIPELINED = 1`).
  - [`tdp_ram_slice.sv`](primitives/tdp_ram_slice.sv) — AMD UG901 single-clock 72-bit True Dual-Port RAM slice with hard 2nd-stage output registers (`OREG_A/B` on `URAM288`, `DOA/DOB_REG` on `RAMB36E2`).
  - [`reduction_table_bank.sv`](primitives/reduction_table_bank.sv) — Shared Horner lookup table bank packing `2 * READ_PHASES` tables per TDP bank (`516 URAM288` blocks for `csail3072_m6` at `READ_PHASES=3`) with per-SLR replicated address/control ports, supporting runtime-loadable RAM (`TABLE_ROM_MODE = 0`) and `$readmemh` ROM (`TABLE_ROM_MODE = 1`).
- `core/`
  - [`squarer_slice.sv`](core/squarer_slice.sv) — 4-stage pipelined parity-balanced symmetric column-paired squarer using per-SLR replicated operand banks and control pipelines (`slice_m_slr*_q`, `en_s{1,2,3}_slr*_q`), static $M$-to-1 operand muxes, `AREG/BREG/PREG` `DSP48E2` multipliers, and pipelined column compressors.
  - [`horner_reducer.sv`](core/horner_reducer.sv) — Multi-phase Horner window modular reducer with 2-stage `SLR1`-hub `vp_m` address distribution and per-SLR shift-register control pipelines (`vp_prep` → `vp_dist` → `rd_en` → `oreg_en` → `sum_s1_en` → `acc_sum_en` → `acc_norm_en`).
  - [`csail2019_solver_core.sv`](core/csail2019_solver_core.sv) — Top-level solver integrating `squarer_slice`, `horner_reducer`, `SLR1`-hub `state_mid_q` → per-SLR `state_slr*_q` operand banks, and the `FOLD_FACTOR * (READ_PHASES + 6) + 5` cycle overlapped schedule FSM.
