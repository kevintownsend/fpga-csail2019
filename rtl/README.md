# RTL (`rtl/`)

Portable SystemVerilog RTL for the CSAIL 2019 modular squaring solver, decoupled from AWS-specific shell wrappers.

## Directory Layout

- `include/` — Shared SystemVerilog packages (`.sv`), parameter definitions, and header files (`.svh`)
- `core/` — Top-level solver pipeline, iteration controller, and modular reduction/squaring datapath
- `primitives/` — Reusable arithmetic building blocks (e.g., wide adders, compressors, DSP48E2 wrappers, limb multipliers)
