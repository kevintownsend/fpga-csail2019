# AWS F2 Custom Logic (`aws/`)

AWS FPGA Hardware Development Kit (HDK) integration targeting **AWS EC2 F2** (`XCVU47P`).

## `cl_csail2019/` Layout

`aws/cl_csail2019/` follows the standard AWS HDK Custom Logic (`CL_DIR`) directory convention:

- `design/` — AWS Shell top-level Custom Logic wrapper (`cl_csail2019.sv`), AXI-Lite OCL register bank, and unused shell tie-offs. References the portable RTL under `../../rtl/` directly rather than duplicating source files.
- `build/constraints/` — AMD Vivado `.xdc` timing, clock, and SLR floorplanning/pblock constraints for VU47P (including [`ooc_clocks.xdc`](cl_csail2019/build/constraints/ooc_clocks.xdc)).
- `build/scripts/` — Vivado out-of-context (OOC) benchmark scripts ([`ooc_synth.tcl`](cl_csail2019/build/scripts/ooc_synth.tcl), [`run_ooc.sh`](cl_csail2019/build/scripts/run_ooc.sh)) and HDK synthesis/implementation scripts to produce a Design Checkpoint (`.dcp`) for AFI creation.
- `verif/` — AWS HDK shell-level simulation tests and scripts.
- `software/runtime/` — AWS HDK C/C++ runtime tests using `fpga_pci` / `fpga_mgmt`.

Generated Vivado outputs (`checkpoints/`, `reports/`, `src_post_encryption/`) and `work/` benchmark outputs are ignored via `.gitignore`.

## Out-of-Context (OOC) Synthesis Benchmarks (`xcvu47p-fsvh2892-2-e`)

Run synthesis (and optional place-and-route with `--do-impl`) before full AWS Shell integration:

```bash
# Synthesis-only sanity check (128-bit)
./aws/cl_csail2019/build/scripts/run_ooc.sh --preset tiny128 --clk-period 3.333 --threads 4

# Synthesis + opt/place/route (256-bit)
./aws/cl_csail2019/build/scripts/run_ooc.sh --preset small256 --clk-period 3.333 --threads 4 --do-impl
```
