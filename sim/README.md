# Simulation (`sim/`)

Self-checking SystemVerilog simulation environment verifying [`rtl/`](../rtl/README.md) bit-for-bit against golden vectors from [`model/`](../model/README.md).

## Files

- [`tb/tb_csail2019_solver_core.sv`](tb/tb_csail2019_solver_core.sv) — Self-checking testbench verifying:
  1. $N$-step sequential squaring (every redundant limb checked on every `iter_done_pulse`, plus exact `FOLD_FACTOR * (READ_PHASES + 7) + 8` cycles/iteration latency).
  2. Auto-checkpoint pause (`chkpt_interval`), state readback, and `resume` to completion.
  3. Adversarial all-`limb_max` (`17'h1FFFF`) worst-case single-step contraction.
- [`scripts/run_sim.sh`](scripts/run_sim.sh) — End-to-end vector generation + simulation runner supporting **Verilator** and **Vivado `xsim`**.

## Running Simulations

```bash
# Verilator (default: tiny128, runtime-loadable BRAM mode TABLE_ROM_MODE=0)
./sim/scripts/run_sim.sh --sim verilator --preset tiny128 --rom-mode 0 --read-phases 1

# Verilator with compile-time ROM mode (TABLE_ROM_MODE=1) and multi-phase TDP reads
./sim/scripts/run_sim.sh --sim verilator --preset tiny128 --rom-mode 1 --read-phases 1
./sim/scripts/run_sim.sh --sim verilator --preset tiny128 --rom-mode 0 --read-phases 2

# Verilator 256-bit (c=9 chunk geometry matching 3072-bit, READ_PHASES=4)
./sim/scripts/run_sim.sh --sim verilator --preset small256 --rom-mode 0 --read-phases 4

# AMD Vivado xsim
./sim/scripts/run_sim.sh --sim xsim --preset small256 --rom-mode 0 --read-phases 4

# Async AXI4-Lite CDC bridge (250 MHz <-> 200 MHz)
just sim-cdc verilator
just sim-cdc xsim
```
