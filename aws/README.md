# AWS F2 Custom Logic (`aws/`)

AWS FPGA Hardware Development Kit (HDK) integration targeting **AWS EC2 F2** (`xcvu47p-fsvh2892-2-e`, **Small Shell**).

## `cl_csail2019/` Layout

`aws/cl_csail2019/` follows the standard AWS HDK Custom Logic (`CL_DIR`) directory convention:

- `design/` — AWS F2 Custom Logic wrapper and portable OCL register subsystem (referencing `../../rtl/` directly):
  - [`cl_csail2019.sv`](cl_csail2019/design/cl_csail2019.sv) — AWS F2 Small Shell top-level (`cl_ports.vh`, unused interface tie-offs, `cl_sh_id0`/`cl_sh_id1`, 2-FF `rst_main_n_sync` synchronizer, `cl_sh_status_vled`).
  - [`cl_csail2019_defines.vh`](cl_csail2019/design/cl_csail2019_defines.vh) & [`cl_id_defines.vh`](cl_csail2019/design/cl_id_defines.vh) — `CL_NAME`, solver parameter macros, and PCI Vendor/Device ID defines.
  - [`csail2019_ocl_top.sv`](cl_csail2019/design/csail2019_ocl_top.sv) & [`csail2019_ocl_regs.sv`](cl_csail2019/design/csail2019_ocl_regs.sv) — Portable 32-bit AXI4-Lite BAR0 slave register bank (with registered 1-cycle `core_start`/`core_resume`/`core_soft_reset` pulses) and solver core wrapper with kept `rst_n_core_q` synchronous reset fanout (cleanly decoupled from `cl_ports.vh` for standalone sim & OOC synthesis).
- `build/constraints/` — AMD Vivado `.xdc` constraints for `XCVU47P`:
  - [`cl_synth_user.xdc`](cl_csail2019/build/constraints/cl_synth_user.xdc) — Synchronizer `ASYNC_REG` / `SHREG_EXTRACT` synthesis properties (preserves `DSP48E2` `PREG` and `URAM288` `OREG` packing).
  - [`cl_timing_user.xdc`](cl_csail2019/build/constraints/cl_timing_user.xdc) — Async reset synchronizer and diagnostic virtual LED/DIP false-path exceptions.
  - [`small_shell_cl_pnr_user.xdc`](cl_csail2019/build/constraints/small_shell_cl_pnr_user.xdc) — Production 3072-bit pure-XDC multi-SLR URAM-aligned bit-slice `pblock` floorplan anchoring hierarchical modules (`u_col_sum`, `u_lo_sum`, `u_hi_sum`, `u_mul`), per-column registers (`partial_col_q`/`acc_q`/`x_lo_q`), per-SLR replicated `state_slr*_q` banks, and 72-bit `URAM288` slices across `SLR0`/`SLR1`/`SLR2`.
  - [`ooc_small256_slr_pnr.xdc`](cl_csail2019/build/constraints/ooc_small256_slr_pnr.xdc) — Single-SLR (`SLR1`) pure-XDC floorplan for `small256` local OOC P&R verification (avoids artificial cross-SLR SLL hops on small cores).
  - [`ooc_clocks.xdc`](cl_csail2019/build/constraints/ooc_clocks.xdc) — Standalone clock constraint for OOC benchmarks.
- `build/scripts/` — AWS F2 HDK DCP build flow & local Vivado OOC benchmarks:
  - [`encrypt.tcl`](cl_csail2019/build/scripts/encrypt.tcl) — Stages `rtl/` + `design/` + AWS unused shell templates into `src_post_encryption/` (with optional `NO_ENCRYPT=1`).
  - [`synth_cl_csail2019.tcl`](cl_csail2019/build/scripts/synth_cl_csail2019.tcl) — HDK synthesis script (`synth_cl_header.tcl` / `synth_cl_footer.tcl`).
  - [`build_f2_afi.sh`](cl_csail2019/build/scripts/build_f2_afi.sh) — Wrapper invoking `aws_build_dcp_from_cl.py -c cl_csail2019 --mode small_shell` and printing S3/AFI registration commands.
  - [`ooc_synth.tcl`](cl_csail2019/build/scripts/ooc_synth.tcl) & [`run_ooc.sh`](cl_csail2019/build/scripts/run_ooc.sh) — Local Vivado OOC synthesis/P&R harness (supports `--use-f2-xdc`).
- `verif/` — Standalone AXI4-Lite OCL simulation suite ([`tb_csail2019_ocl_top.sv`](cl_csail2019/verif/tb/tb_csail2019_ocl_top.sv), [`run_ocl_sim.sh`](cl_csail2019/verif/scripts/run_ocl_sim.sh)) plus minimal compile/lint stubs under `verif/stubs/` for validating `cl_csail2019.sv` without `$HDK_DIR`.
- `software/runtime/` — AWS F2 C BAR0 runtime library ([`csail2019_fpga_pci.h`](cl_csail2019/software/runtime/csail2019_fpga_pci.h), [`csail2019_fpga_pci.c`](cl_csail2019/software/runtime/csail2019_fpga_pci.c)) over `fpga_pci`/`fpga_mgmt`, bring-up CLI ([`test_csail2019.c`](cl_csail2019/software/runtime/test_csail2019.c)), and local `MOCK=1` shim (`Makefile`). Used directly by [`sw/`](../sw/README.md).

Generated Vivado outputs (`checkpoints/`, `reports/`, `src_post_encryption/`) and `work/` benchmark/sim outputs are ignored via `.gitignore`.

## `XCVU47P` Small Shell Spatial SLR Floorplanning

Rather than splitting `reduction_table_bank` by bank index (which creates excessive inter-SLR bus crossings), [`small_shell_cl_pnr_user.xdc`](cl_csail2019/build/constraints/small_shell_cl_pnr_user.xdc) dynamically partitions cells into **spatial bit slices** co-locating each 72-bit URAM slice with its corresponding Horner column compressors and squarer tiles (verified `xcvu47p-fsvh2892-2-e` clock-region bounds):

| Pblock | Clock Regions | Capacity (`DSP48E2` / `URAM288`) | Assigned CSAIL 2019 Modules (`3072b, M=6, p=2` Example) |
| --- | --- | --- | --- |
| `pblock_CL_SLR0` | Non-static Small Shell CRs & partial-CR bounds in `SLR0` | `2,880` / `320` (SLR total) | Lower URAM slices `0..14` (`270 URAM288`), `gen_col[0..67]`, `gen_tile[0..10]`, `state_slr0_q` |
| `pblock_CL_SLR1` | Non-static Small Shell CRs & partial-CR bounds in `SLR1` (`SNAPPING_MODE ON`) | `3,072` / `320` (SLR total) | `u_ocl_regs` (Small Shell OCL), middle URAM slices `15..28` (`252 URAM288`), `gen_col[68..129]`, `gen_tile[11..20]`, `state_slr1_q` |
| `pblock_CL_SLR2` | `CLOCKREGION_X0Y8:CLOCKREGION_X7Y11` | `3,072` / `320` (SLR total) | Upper URAM slices `29..42` (`252 URAM288`), `gen_col[130..191]`, `gen_tile[21..31]` + `u_top_mul`, `state_slr2_q` (freed by `--mode small_shell`) |

### Clocking (`clk_main_a0` vs Optional `AWS_CLK_GEN`)

`cl_csail2019` runs directly on the F2 Shell's fixed 250 MHz `clk_main_a0` clock, so `AWS_CLK_GEN` is not required for single-clock 250 MHz operation (`aws_clkgen_deassert_resets` is unnecessary). To tune `clk_core` above 250 MHz in a future build, instantiate `AWS_CLK_GEN` with CDC bridges around `csail2019_ocl_regs` and pass AWS clock recipe flags to `aws_build_dcp_from_cl.py`.

## Building the AWS F2 DCP & Creating an AFI

Inside an AWS FPGA Developer AMI environment (after `pushd ~/aws-fpga && source ./hdk_setup.sh && popd`):

```bash
# Preview exact aws_build_dcp_from_cl.py invocation and AFI registration commands
./aws/cl_csail2019/build/scripts/build_f2_afi.sh --dry-run

# Build Small Shell DCP and upload to S3
./aws/cl_csail2019/build/scripts/build_f2_afi.sh \
  --mode small_shell \
  --flow BuildAll \
  --place SSI_SpreadLogic_high \
  --phy-opt AggressiveExplore \
  --route Explore \
  --s3-bucket <my-afi-bucket> \
  --s3-dcp-key csail2019/dcp \
  --s3-logs-key csail2019/logs

# Register the Amazon FPGA Image (AFI / AGFI)
aws ec2 create-fpga-image \
  --name cl_csail2019_small_shell \
  --description "CSAIL 2019 3072-bit modular squaring solver" \
  --input-storage-location Bucket=<my-afi-bucket>,Key=csail2019/dcp/<dcp_tar_name>.Developer_CL.tar \
  --logs-storage-location Bucket=<my-afi-bucket>,Key=csail2019/logs/
```

Pass `--no-encrypt` for unencrypted open-source/debug DCP builds inside the AWS HDK.

## Standalone OCL Verification (Verilator & Vivado `xsim`)

```bash
# Verilator (with cl_csail2019.sv lint check)
./aws/cl_csail2019/verif/scripts/run_ocl_sim.sh --sim verilator --preset tiny128 --rom-mode 0 --read-phases 1 --lint-cl

# Vivado xsim (4-state simulation + cl_csail2019.sv compile check)
./aws/cl_csail2019/verif/scripts/run_ocl_sim.sh --sim xsim --preset tiny128 --rom-mode 0 --read-phases 2 --lint-cl
```

## Out-of-Context (OOC) Synthesis Benchmarks (`xcvu47p-fsvh2892-2-e`)

```bash
# OCL wrapper + core synthesis & multi-SLR P&R with F2 constraints (256-bit @ 250 MHz)
./aws/cl_csail2019/build/scripts/run_ooc.sh --top csail2019_ocl_top --preset small256 --read-phases 1 --clk-period 4.0 --threads 4 --do-impl --use-f2-xdc
```
