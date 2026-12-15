# AWS F2 Custom Logic (`aws/`)

AWS FPGA Hardware Development Kit (HDK) integration targeting **AWS EC2 F2** (`XCVU47P`, Small Shell).

## `cl_csail2019/` Layout

`aws/cl_csail2019/` follows the standard AWS HDK Custom Logic (`CL_DIR`) directory convention:

- `design/` — AWS F2 Custom Logic wrapper and portable OCL register subsystem (referencing `../../rtl/` directly):
  - [`cl_csail2019.sv`](cl_csail2019/design/cl_csail2019.sv) — AWS F2 Small Shell top-level (`cl_ports.vh`, unused interface tie-off templates, `cl_sh_id0`/`cl_sh_id1`, 2-FF `rst_main_n` synchronizer, `cl_sh_status_vled`).
  - [`cl_csail2019_defines.vh`](cl_csail2019/design/cl_csail2019_defines.vh) & [`cl_id_defines.vh`](cl_csail2019/design/cl_id_defines.vh) — `CL_NAME`, solver parameter macros, and PCI Vendor/Device ID defines.
  - [`csail2019_ocl_top.sv`](cl_csail2019/design/csail2019_ocl_top.sv) & [`csail2019_ocl_regs.sv`](cl_csail2019/design/csail2019_ocl_regs.sv) — Portable 32-bit AXI4-Lite BAR0 slave register bank and solver core wrapper (cleanly decoupled from `cl_ports.vh` for standalone sim & OOC synthesis).
- `build/constraints/` — AMD Vivado `.xdc` timing, clock, and SLR floorplanning/pblock constraints for VU47P (including [`ooc_clocks.xdc`](cl_csail2019/build/constraints/ooc_clocks.xdc)).
- `build/scripts/` — Vivado out-of-context (OOC) benchmark scripts ([`ooc_synth.tcl`](cl_csail2019/build/scripts/ooc_synth.tcl), [`run_ooc.sh`](cl_csail2019/build/scripts/run_ooc.sh)).
- `verif/` — Standalone AXI4-Lite OCL simulation suite ([`tb_csail2019_ocl_top.sv`](cl_csail2019/verif/tb/tb_csail2019_ocl_top.sv), [`run_ocl_sim.sh`](cl_csail2019/verif/scripts/run_ocl_sim.sh)) plus minimal compile/lint stubs under `verif/stubs/` for validating `cl_csail2019.sv` without `$HDK_DIR`.
- `software/runtime/` — AWS F2 C BAR0 runtime library ([`csail2019_fpga_pci.h`](cl_csail2019/software/runtime/csail2019_fpga_pci.h), [`csail2019_fpga_pci.c`](cl_csail2019/software/runtime/csail2019_fpga_pci.c)) over `fpga_pci`/`fpga_mgmt`, bring-up CLI ([`test_csail2019.c`](cl_csail2019/software/runtime/test_csail2019.c)), and local `MOCK=1` shim (`Makefile`). Used directly by [`sw/`](../sw/README.md).

Generated Vivado outputs (`checkpoints/`, `reports/`, `src_post_encryption/`) and `work/` benchmark/sim outputs are ignored via `.gitignore`.

## Standalone OCL Verification (Verilator & Vivado `xsim`)

Run full AXI4-Lite BAR0 tests (table streaming, state load, checkpoint pause/resume, host pause/resume, `DONE` readout, `SOFT_RESET` + adversarial check) and optionally lint/compile `cl_csail2019.sv` (`--lint-cl`):

```bash
# Verilator (with cl_csail2019.sv lint check)
./aws/cl_csail2019/verif/scripts/run_ocl_sim.sh --sim verilator --preset tiny128 --rom-mode 0 --read-phases 1 --lint-cl

# Vivado xsim (4-state simulation + cl_csail2019.sv compile check)
./aws/cl_csail2019/verif/scripts/run_ocl_sim.sh --sim xsim --preset tiny128 --rom-mode 0 --read-phases 2 --lint-cl
```

## Out-of-Context (OOC) Synthesis Benchmarks (`xcvu47p-fsvh2892-2-e`)

Run synthesis (and optional place-and-route with `--do-impl`) before full AWS Shell integration:

```bash
# OCL wrapper + core synthesis benchmark (256-bit @ 250 MHz)
./aws/cl_csail2019/build/scripts/run_ooc.sh --top csail2019_ocl_top --preset small256 --read-phases 1 --clk-period 4.0 --threads 4

# Core-only synthesis + opt/place/route (256-bit)
./aws/cl_csail2019/build/scripts/run_ooc.sh --preset small256 --clk-period 3.333 --threads 4 --do-impl
```
