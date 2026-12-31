# fpga-csail2019

[![CI](https://github.com/kevintownsend/fpga-csail2019/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/kevintownsend/fpga-csail2019/actions/workflows/ci.yml)

An open-source chip design for the calculation behind MIT's CSAIL 2019 time-lock puzzle: squaring a 3072-bit number over and over. It runs on an FPGA (a chip whose circuits can be reprogrammed) that you can rent by the hour on AWS.

**It works on real hardware.** In December 2026 it solved the puzzle's first milestone, 268 million squarings, in 101 seconds on an AWS F2 instance. The answer matched the same calculation done in software.

## Results

| | Measured on one AWS `f2.6xlarge` |
| --- | --- |
| Speed | **2.66 million squarings per second**, or 375 nanoseconds each (75 clock cycles at 200 MHz) |
| First puzzle milestone | 268,435,456 squarings (2<sup>28</sup>) in 101 seconds |
| Correctness | The milestone answer, and four results along the way, match software exactly |
| Compared with a CPU | About 5 times faster than one core of a laptop processor (GMP on an AMD Ryzen 7 PRO 6850U) |
| Power | 10 W for the FPGA's core supply during a run |

This milestone had already been solved by the authors of the paper below. The [architecture document](docs/architecture.md) has the full list of hardware checks.

## What is the puzzle?

In 2019 Ron Rivest, the R in RSA encryption, [locked a secret message](https://people.csail.mit.edu/rivest/pubs/Riv19f.new-puzzle.txt) behind a calculation meant to take until about 2034. Start with 2, square it, keep the remainder after dividing by a fixed 3072-bit number $n$, and repeat 2<sup>56</sup> (72 quadrillion) times:

$$W(0) = 2, \qquad W(i+1) = W(i)^2 \bmod n$$

Every step needs the answer from the step before, so adding more chips doesn't help. The only known way to finish sooner, without knowing the factors of $n$, is to make each squaring faster.

**Can this design open the time capsule?** Not realistically: at this speed the full puzzle would take more than 800 years. The puzzle also has 28 smaller milestones, each twice as long as the one before. The first is the 101-second run above.

## How it works

```mermaid
flowchart TB
    H["Host computer<br/>(Python and C)"] -->|"starting value,<br/>lookup tables"| W
    subgraph F["FPGA"]
        W["Current 3072-bit number"] --> S["Square it<br/>(3,121 multipliers)"]
        S --> R["Reduce modulo n<br/>(lookup tables)"]
        R -->|"one lap:<br/>75 clock cycles"| W
    end
    W -->|"results,<br/>checkpoints"| H
```

- **No long carries.** The number is stored as 193 small overlapping pieces, so a carry never has to ripple across all 3072 bits.
- **Reused multipliers.** Each squaring is split into six parts, so the same 3,121 multipliers are used six times.
- **Tables instead of division.** The host loads tables made for $n$ in about 3 seconds, and the chip uses them to find the remainder.
- **Safe to interrupt.** The host software can save checkpoints, pause a run and resume it later.

The design follows [*CSAIL2019 Crypto-Puzzle Solver Architecture*](https://doi.org/10.1145/3543622.3573184) by Sergey Gribok, Bogdan Pasca and Martin Langhammer, adapted from Intel to AMD FPGAs. The authors used their own solver to compute the [first 23 milestones](https://doi.org/10.1145/3639056).

## Try it without an FPGA

With Python 3 and nothing else, you can run the host software against a model of the chip, using a small 128-bit number, and then check the saved result:

```bash
git clone https://github.com/kevintownsend/fpga-csail2019.git
cd fpga-csail2019

python3 -m sw.cli --backend mock --mock-preset tiny128 run \
  --target-iter 16 --chkpt-interval 4 --milestones 4,8,16 --chkpt-dir work/demo
python3 -m sw.cli verify-checkpoint work/demo/latest.json --preset tiny128
```

With [Verilator](https://www.veripool.org/verilator/) installed, you can also simulate the hardware design itself:

```bash
./sim/scripts/run_sim.sh --sim verilator --preset tiny128
```

## Run it on AWS

You need your own AWS account, and AWS charges for both steps:

1. [Build the FPGA image](docs/playbook_bitfile_creation_on_aws.md) on a rented server. This takes a few hours.
2. [Load it on an F2 instance and run it](docs/playbook_run_on_f2.md). New accounts may first have to ask AWS for permission to use F2.

## Find your way around

| Directory | What's inside |
| --- | --- |
| [`docs/`](docs/README.md) | Architecture, AWS playbooks and references |
| [`rtl/`](rtl/README.md) | The solver itself, in SystemVerilog |
| [`aws/`](aws/README.md) | What connects the solver to AWS F2: wrapper, build scripts and constraints |
| [`sw/`](sw/README.md) | Host software: control, checkpoints and verification |
| [`model/`](model/README.md) | Python reference model and test vectors |
| [`sim/`](sim/README.md) | Testbenches and simulation scripts |

## License

[Apache License 2.0](LICENSE)
