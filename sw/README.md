# Host Software (`sw/`)

Host-side utilities for controlling, checkpointing, and verifying the solver on AWS EC2 F2 instances.

## Planned Contents

- Register-level control utilities (loading modulus/initial state, starting/pausing execution, reading iteration counters)
- Periodic checkpoint persistence and software verification of intermediate $W(k)$ values
- Integration wrappers over the AWS FPGA runtime libraries (`fpga_pci`, `fpga_mgmt`)
