# fpga-csail2019

An open-source SystemVerilog implementation and port of the CSAIL 2019 time-lock puzzle FPGA solver architecture, targeting **AWS EC2 F2** instances (AMD Virtex UltraScale+ VU47P).

## Overview

The CSAIL 2019 time-lock puzzle requires computing a long chain of sequential modular squarings:

$$W(i+1) = W(i)^2 \bmod n$$

where $n$ is a 3072-bit modulus and the puzzle spans $t = 2^{56}$ iterations. Because the computation is inherently sequential, overall solver throughput depends directly on minimizing single-iteration latency while meeting timing closure on chip-wide 3072-bit datapaths.

This repository separates portable SystemVerilog solver RTL from the AWS F2 Hardware Development Kit (HDK) Custom Logic (`cl_csail2019`) wrapper so that core arithmetic blocks can be developed, simulated, and verified independently before integrating with the AWS Shell.

## Repository Structure

| Directory | Purpose |
| --- | --- |
| [`docs/`](docs/README.md) | Architecture specifications, design notes, and external references |
| [`rtl/`](rtl/README.md) | Portable SystemVerilog RTL (headers, solver core, arithmetic primitives) |
| [`sim/`](sim/README.md) | Unit and top-level testbenches and simulation scripts |
| [`model/`](model/README.md) | Golden reference model and test vector generation |
| [`sw/`](sw/README.md) | Host-side control, checkpointing, and verification utilities |
| [`aws/`](aws/README.md) | AWS F2 HDK Custom Logic (`cl_csail2019`) wrapper, build scripts, and constraints |

## License

This project is licensed under the [Apache License 2.0](LICENSE).
