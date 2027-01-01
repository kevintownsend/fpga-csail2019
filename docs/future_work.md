# Future Work

What limits the speed of the AWS F2 build, and what could make it faster. Written in December 2026, after the 200 MHz build (Run 14) passed its hardware tests, and compared with the published Intel solver this design adapts.

Only today's configuration has been built and measured. Every other speed on this page is an estimate at the same 200 MHz clock, and any of them could fail timing when built.

## Summary

- **The reduction chain takes most of the time.** 66 of the 75 cycles per squaring are six reduction steps that must run one after another.
- **Other fold factors fit the chip.** Fold factor 4 with 4 read phases needs 53 cycles (1.42× faster), and fold factor 3 needs 42 (1.79×). Both need no new logic, only parameter and floorplan changes, and both pass the model's bound proof.
- **The published solver has no chain.** It multiplies each overflowing piece by a precomputed constant and adds the results, so nothing waits for an earlier reduction. The same idea here would take about 30 cycles, roughly 2.5× faster, but needs a new reducer.
- **Wider multipliers wouldn't help on their own.** The 17×17 products use 65% of each `DSP48E2`, but the multipliers do useful work in only 6 of the 75 cycles.
- **Nothing checks the arithmetic.** A residue check would let the host verify any result almost instantly, and would make a faster clock safe to try.

## 1. Where the 75 cycles go

The F2 build uses fold factor `M = 6` and `READ_PHASES = 4`. One squaring takes `M × (READ_PHASES + 7) + 9 = 75` cycles (see section 4.2 of [architecture.md](architecture.md)):

| Part | Cycles | What happens |
| --- | --- | --- |
| Six reduction steps | 6 × 11 = 66 | Each step forms table addresses from the previous step's result, sends them to all three SLRs, reads 70 tables over 4 read phases, adds the entries in a two-stage adder tree, then accumulates and normalizes |
| Squarer pipeline fill | 6 | `PH_S0_0` to `PH_S0_5`: the first slice passes through the squarer |
| State hand-off | 3 | `PH_STATE_NORM`, `PH_STATE_DIST` and `PH_STATE_SETTLE` copy the new number to every SLR |

The steps can't overlap. Step *m* + 1 needs the top limbs of step *m*'s result to form its table addresses: this is the Horner chain in [`horner_reducer.sv`](../rtl/core/horner_reducer.sv) and in `reduce_step` in [`solver_model.py`](../model/solver_model.py).

The squarer doesn't depend on the reducer: [`squarer_slice.sv`](../rtl/core/squarer_slice.sv) reads only the current number. But it gets a new slice only once per step, so its 3,121 multipliers do useful work in 6 of the 75 cycles. The build uses 3,121 of the roughly 7,940 `DSP48E2` slices the Small Shell leaves (39%), and 387 of the chip's 960 `URAM288` blocks (40%).

**The clock is limited by wires, not logic.** In Run 14's timing report, the ten worst setup paths are 94.9–98.4% routing delay, with 0 or 1 logic levels. The design is already pipelined about as finely as it can be, and each register added inside a reduction step costs `M` = 6 cycles per squaring. More speed has to come from fewer cycles.

## 2. Comparison with the published solver

The design adapts [Gribok, Pasca and Langhammer, *CSAIL2019 Crypto-Puzzle Solver Architecture* (FPGA 2023)](https://www.bogdan-pasca.org/resources/publications/2023-FPGA-CSAIL2019-Author-Copy.pdf) to AMD's chip. Their figures below come from the paper's author copy.

| | This design (F2, Run 14) | Gribok, Pasca and Langhammer |
| --- | --- | --- |
| FPGA | AMD Virtex UltraScale+ `XCVU47P` | Intel Agilex `AGFB014`, slowest speed grade |
| Multipliers | 3,121 `DSP48E2` at 17×17 | 3,891 DSP blocks at 27×27 (86% of 4,510) |
| Number format | 193 digits of 17 bits (16 + 1 spare) | 121 digits of 27 bits (26 + 1 spare) |
| Squaring shortcut (each cross product once) | Yes | No, a general multiplier |
| Squaring split into | 6 slices | 8 iterations |
| Reduction | URAM lookup tables, chained from step to step | Multiplication by precomputed constants in DSPs, no chain |
| Cycles per squaring | 75 | 19 |
| Clock | 200 MHz | 350 MHz |
| Time per squaring | 375 ns | 54 ns |
| First milestone (2<sup>28</sup> squarings) | 100.8 s | 14.57 s |
| Error detection | None | Residue check modulo *n*·*p* |

Much is the same: digits with a spare bit so carries stay local, a squaring split over several cycles starting from the most significant end, and reduction overlapped with multiplication.

The difference is how the overflow is reduced. In their design, the part of each iteration's result that overflows the number format is multiplied by constants 2<sup>*k*</sup> mod *n* for its exact position *k*, and the products are added to a running total. Nothing waits for an earlier reduction, so the only value carried from one cycle to the next is a sum. Their deep pipeline is paid once per squaring: 12 pipeline stages plus 8 iterations, minus one, is 19 cycles.

Here, each step shifts the previous result up by one window and reduces the overflow with the same set of tables. Sharing one set is what makes the tables fit: one set is 82.6 Mb, and a set per window would be six times that, far more than all the chip's URAM. But sharing chains the steps, so the 11-cycle step is paid six times per squaring.

The F2 chip isn't the limit. The Small Shell's share of about 7,940 `DSP48E2` slices at 26×17 bits has slightly more raw multiplier capacity than their whole chip's 4,510 blocks at 27×27: about 3.5 million against 3.3 million bit products per cycle.

For scale, the paper also cites the 2019 VDF contest's 1024-bit designs on AWS F1, which reached 28.6 ns and then 25.2 ns per squaring. A 1024-bit squaring is about a ninth of the work of a 3072-bit one.

## 3. Ways to make it faster

### 3.1 Other fold factors and read phases

These need no new logic. All rows pass the model's bound proof (`prove_bounds` in [`solver_model.py`](../model/solver_model.py)), and the speedups assume the same 200 MHz clock.

| Fold factor | Read phases | `URAM288` | Multipliers per slice | Cycles | ns per squaring | Speedup |
| --- | --- | --- | --- | --- | --- | --- |
| **6 (built)** | **4** | **387** | **3,121** | **75** | **375** | **1.00×** |
| 6 | 3 | 516 | 3,121 | 69 | 345 | 1.09× |
| 6 | 2 | 774 | 3,121 | 63 | 315 | 1.19× |
| 4 | 4 | 559 | 4,681 | 53 | 265 | 1.42× |
| 4 | 3 | 731 | 4,681 | 49 | 245 | 1.53× |
| 3 | 4 | 731 | 6,241 | 42 | 210 | 1.79× |

How the columns are worked out:

- Tables = 2 × (192 / `M` + 3). Banks = tables ÷ (2 × read phases), rounded up. `URAM288` = 43 × banks.
- Cycles = `M` × (read phases + 7) + 9.
- Multipliers per slice: the largest of the `M` slices of the 18,721 products, about 18,721 / `M`.

Fewer steps beat fewer read phases because each step has a fixed cost of 7 cycles: removing two steps saves 22 cycles, while removing two read phases saves 12.

Settings that don't fit or don't help:

- **More than 4 read phases.** [`reduction_table_bank.sv`](../rtl/primitives/reduction_table_bank.sv) gives every table a 512-entry slot (`BANK_DEPTH = 2 × READ_PHASES × 512`). Beyond 4 phases a bank outgrows one `URAM288` (4,096 entries) and needs two, so URAM use goes up instead of down.
- **Fold factor 2** needs 9,361 multipliers per slice, more than the Small Shell leaves.
- **Fold factor 4 with 2 read phases** (1,118 `URAM288`) and **fold factor 3 with 3** (989) need more than the chip's 960.

Work and risks:

- CI already simulates fold factor 4 on the `tiny128` and `small256` presets. Fold factor 3 has never been simulated, and neither has been simulated at 3072 bits.
- The squarer's tile ranges in [`small_shell_cl_pnr_user.xdc`](../aws/cl_csail2019/build/constraints/small_shell_cl_pnr_user.xdc) are set for fold factor 6 and need rebalancing. The URAM placement goes by bit slice, so it carries over.
- The host needs no changes: it reads the fold factor, read phases and cycle count from the card's build ID.
- In each read phase, every output limb's adder sums 2 × banks + 2 inputs: 20 today, 28 for fold factor 4 with 4 phases, and 36 for fold factor 3. The adder tree may need a third stage, which would cost one cycle per step.
- With 50–100% more multipliers, closing timing at 200 MHz isn't guaranteed, and each attempt is a paid build.

### 3.2 Shorter steps

Keeping the accumulator in carry-save form, and folding its carry into the next step's address calculation, should remove the normalize cycle from each step. That saves `M` cycles per squaring: 6 today, or 4 at fold factor 4.

### 3.3 Reduce each window on its own

This applies the published solver's idea to this design: reduce each slice's overflow independently and add the results.

- Each slice's high window has 35 limbs of up to 18 bits. Their carries are split off first, because a `DSP48E2` multiplies 26×17 bits unsigned. Each limb is then multiplied by a 3,072-bit constant 2<sup>*k*</sup> mod *n* for its exact position, cut into 24-bit pieces so that one `DSP48E2` handles each piece. That is 128 multipliers per limb, or 4,480 per window.
- Reducing one window every 2 cycles needs about 2,240 multipliers, or about 5,360 with the squarer (68% of the Small Shell's share).
- The constants are 6 × 35 = 210 values of 3,072 bits, about 0.65 Mb, instead of 82.6 Mb of tables. All 387 `URAM288` blocks are freed, and loading at startup drops from about 2.8 s to a fraction of a second.
- The running total grows by up to 24 bits, so the number format needs one more limb.

Estimated cycles: the six slices enter the squarer 2 cycles apart (10 cycles), and the last leaves it 6 cycles later. Then come splitting carries (1), multiplying by constants (about 4, plus 1 because the shared multipliers take each window in two halves), adding (about 3), accumulating and normalizing (2), and the state hand-off (3). That is about 30 cycles, or 150 ns at 200 MHz: roughly 2.5× faster than today. Fan-out to multipliers on all three SLRs could push it to about 33.

Letting a slice enter every cycle isn't realistic. It needs a whole window's 4,480 multipliers at once, or about 7,600 with the squarer: 96% of the Small Shell's share.

It means a new reducer, a new model and bound proof, new tests and a new floorplan, so it's a research project rather than a tuning step.

## 4. Could the multipliers use their full width?

A `DSP48E2` multiplies 27×18 bits signed, or 26×17 unsigned. Today's 17×17 products use 65% of that (289 of 442 bit products).

- The squarer computes each cross product once and doubles it. That works because both copies of the number are cut into the same 17-bit digits; cutting one copy into 26-bit digits breaks it. Rectangular tilings of the product triangle exist, but they make the column sums much messier.
- Saving multipliers only speeds things up if it allows a smaller fold factor, and fold factors 4 and 3 already fit with 17×17 digits.
- The full width does pay off in the reducer of section 3.3. There one operand is a constant with no spare bit, so 24-bit pieces work and need a third fewer multipliers than 16-bit ones.

## 5. Checking results and the clock

### 5.1 A residue check

Nothing checks the arithmetic today. The SHA-256 in [`sw/checkpoint.py`](../sw/checkpoint.py) proves a checkpoint file wasn't damaged, not that the FPGA computed it correctly. The only way to verify a run is to repeat it with GMP, which is 4.9× slower than the card.

The published solver computes modulo *n*·*p* instead of *n*, where *p* is a 32-bit prime. The answer modulo *n* is unchanged, and after *K* squarings the host can check the result `x` in microseconds:

```python
x % p == pow(2, pow(2, K, p - 1), p)
```

The paper uses *p* = 4,294,963,787. Because (*p* − 1)/2 is also prime, later squarings can't turn a wrong value back into the right one unless it was wrong by exactly a sign modulo *p*. A random error therefore goes unnoticed about once in 2.1 billion times, the figure the paper gives.

The cost is a wider number format. *n*·*p* has 3,104 bits, and the limb count must stay a multiple of the fold factor:

| Fold factor | Format | Multipliers per slice | `URAM288` | Cycles |
| --- | --- | --- | --- | --- |
| 6 | 3,168 bits (198 limbs) | 3,317 (+6%) | 396 | 75 |
| 4 | 3,136 bits (196 limbs) | 4,876 (+4%) | 572 | 53 |

Both pass the model's bound proof, and the change could go into the same build as a new fold factor.

### 5.2 A faster clock

The paper runs its solver 10% faster than its timing tools signed off, relying on the residue check to catch errors, and expects to reach 25% above that figure by monitoring power. Run 14 met 200 MHz with 19 ps to spare in Vivado's worst-case analysis, so the real chip probably has some margin at normal temperatures, but that is untested.

The clock here is fixed when the image is built (`CLK_CFG_ID`: 250, 200, 187.5 or 125 MHz). Trying a faster clock needs either an MMCM that can be reprogrammed at run time through its DRP port, or one build per frequency. Either is only safe with the residue check.

## 6. Suggested order

1. **The residue check**, together with step 2 if possible. It makes every later result checkable and allows clock experiments.
2. **Fold factor 4 with 4 read phases**: about 1.4× for parameter and floorplan changes, in one paid build.
3. **Reducing each window on its own**: roughly 2.5×, but a research project.

## Sources

- Sergey Gribok, Bogdan Pasca and Martin Langhammer, *CSAIL2019 Crypto-Puzzle Solver Architecture*, FPGA 2023: [author copy](https://www.bogdan-pasca.org/resources/publications/2023-FPGA-CSAIL2019-Author-Copy.pdf), DOI [10.1145/3543622.3573184](https://doi.org/10.1145/3543622.3573184). A [journal version](https://doi.org/10.1145/3639056) followed in 2024.
- This repository: the model's bound proof and cycle formula, the RTL parameters, and Run 14's timing report.
