# Architecture Specification

> **Status:** Draft template — fill in detailed parameters and microarchitectural decisions as the design evolves.

## 1. Problem Specification

- **Computation:** Sequential modular squaring $W(i+1) = W(i)^2 \bmod n$
- **Operand / Modulus Width:** 3072 bits
- **Iteration Count:** $t = 2^{56}$ sequential steps
- **Primary Optimization Metric:** Wall-clock time per squaring ($\text{cycles/iteration} \times T_{\text{clk}}$)

## 2. Target Platform (AWS EC2 F2)

- **Device:** AMD Virtex UltraScale+ `XCVU47P` (3 Super Logic Regions: SLR0, SLR1, SLR2)
- **Key Arithmetic Resources:** DSP48E2 slices, LUT/CARRY8 fabric, UltraRAM/BRAM for constants and checkpoints
- **Clocking & SLR Considerations:**
  - Target clock frequency and AWS Shell clock recipe selection (_TBD_)
  - Minimizing or pipelining SLL (Super Long Line) crossings across SLR boundaries for 3072-bit buses
  - Floorplanning and pblock constraints to keep the critical squaring loop localized within or cleanly partitioned across SLRs

## 3. Solver Microarchitecture

_Placeholders for the core arithmetic design choices:_

- **Number Representation:** _TBD (e.g., redundant / carry-save / polynomial-limb / Montgomery residue representation)_
- **Squarer Datapath:** _TBD (e.g., symmetric partial-product exploitation, DSP48E2 tiling, compressor trees)_
- **Modular Reduction:** _TBD (e.g., Barrett, Montgomery, or lookup/precomputed reduction folded into the squaring loop)_
- **Pipeline Latency & Loop Scheduling:** _TBD (pipeline depth in clock cycles, single-loop vs. interleaved multi-puzzle execution if applicable)_

## 4. AWS Shell & Host Interface

- **Wrapper:** `aws/cl_csail2019/` integrates the portable RTL core with the AWS F2 Shell
- **Control & Status Interface (AXI-Lite OCL):**
  - Control registers: start, stop/pause, soft reset, target iteration threshold
  - Data registers: load initial value $W(0)$ and modulus/precomputed constants (3072-bit word-mapped banks)
  - Status & Checkpointing: current iteration counter, busy/done flags, periodic readback of intermediate state $W(k)$
- **Unused Shell Interfaces:** Tie-off / stubbing strategy for DMA PCIS, HBM, or DDR4 interfaces if not required by the solver

## 5. Verification Strategy

- **Golden Reference Model (`model/`):** Arbitrary-precision software reference generating test vectors ($W(0)$, $n$, intermediate checkpoints, and expected $W(k)$)
- **Unit & Core Simulation (`sim/`):** Self-checking SystemVerilog testbenches for arithmetic primitives and the full modular squaring loop
- **AWS HDK Simulation (`aws/cl_csail2019/verif/`):** Shell-level AXI-Lite register read/write and end-to-end checkpoint verification before AFI build
