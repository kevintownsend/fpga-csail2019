# Documentation

This directory holds architecture specifications, hardware design notes, and reference links for `fpga-csail2019`.

## Contents

- [Architecture Specification](architecture.md) — Target platform (`XCVU47P` / AWS F2 Small Shell), 17-bit redundant limb `AREG/BREG/PREG` `DSP48E2` mapping, 6-stage pipelined squarer + 2-stage pipelined column compressors, `387 URAM288` TDP table banks, per-SLR state replication, 3-SLR Small Shell floorplan, OCL AXI-Lite register map, and bring-up status.
- [Design Review](design_review.md) — Where the 75 cycles per squaring go, a comparison with the published Intel solver, and estimated gains from other fold factors, a constant-multiplication reducer and a residue check.
- [Playbook: AWS F2 Bitfile Creation](playbook_bitfile_creation_on_aws.md) — End-to-end steps to launch an AWS FPGA Developer AMI EC2 instance, copy the repo to it, build the Small Shell DCP, and register an AFI/AGFI, plus notes for running the flow with AI agents.
- [Playbook: Running on AWS F2](playbook_run_on_f2.md) — End-to-end steps to launch an `f2.6xlarge` instance, build `libcsail2019_pci.so`, load the AGFI, verify hardware correctness, and run checkpointed CSAIL 2019 workloads.

## References

- **MIT CSAIL 2019 Time-Lock Puzzle:** Ronald L. Rivest (May 2019), *CSAIL 2019 Time Capsule Crypto-Puzzle* — 3072-bit composite modulus $n$, $W(0) = 2$, $t = 2^{56}$ sequential squarings, and milestone puzzles $t = 2^k$ ($28 \le k < 56$).
- **CSAIL 2019 FPGA Solver Architecture:** Sergey Gribok, Bogdan Pasca, and Martin Langhammer, *"CSAIL2019 Crypto-Puzzle Solver Architecture"*, ACM/SIGDA International Symposium on Field-Programmable Gate Arrays (FPGA 2023), DOI: `10.1145/3543622.3573184`.
- **Low-Latency Redundant Modular Squaring (UltraScale+ Baseline):** Erdinç Öztürk, *"Design and Implementation of a Low-Latency Modular Multiplication Algorithm"* (IEEE TCAS-I / MIT VDF Day 2019), and the open-source UltraScale+ `vdf-fpga` reference (`supranational/vdf-fpga`).
- **AWS EC2 F2 Hardware Development Kit (`aws-fpga`):** AWS F2 HDK documentation covering the `XCVU47P` device, `Small Shell` (`--mode small_shell`) vs. `XDMA Shell`, OCL AXI-Lite BAR0 interface, SLR floorplanning, and `AWS_CLK_GEN` clock recipes.
