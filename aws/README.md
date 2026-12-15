# AWS F2 Custom Logic (`aws/`)

AWS FPGA Hardware Development Kit (HDK) integration targeting **AWS EC2 F2** (`XCVU47P`).

## `cl_csail2019/` Layout

`aws/cl_csail2019/` follows the standard AWS HDK Custom Logic (`CL_DIR`) directory convention:

- `design/` — AWS Shell top-level Custom Logic wrapper (`cl_csail2019.sv`), AXI-Lite OCL register bank, and unused shell tie-offs. References the portable RTL under `../../rtl/` directly rather than duplicating source files.
- `build/constraints/` — AMD Vivado `.xdc` timing, clock, and SLR floorplanning/pblock constraints for VU47P.
- `build/scripts/` — HDK synthesis/implementation Tcl/shell scripts to produce a Design Checkpoint (`.dcp`) for AFI creation.
- `verif/` — AWS HDK shell-level simulation tests and scripts.
- `software/runtime/` — AWS HDK C/C++ runtime tests using `fpga_pci` / `fpga_mgmt`.

Generated Vivado outputs (`checkpoints/`, `reports/`, `src_post_encryption/`) are ignored via `.gitignore`.
