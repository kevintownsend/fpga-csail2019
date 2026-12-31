# Architecture Specification

> **Status:** v1.1 200 MHz Target Architecture (200 MHz timing **closed in Run 14** and **verified on an `f2.6xlarge`**; see Section 6) — Core RTL, self-locking 200 MHz `clk_core` MMCM + async AXI4-Lite CDC bridge, AWS F2 Small Shell wrapper, C11/Python runtime, and verification suites are implemented and verified locally. Locked 3072-bit production defaults in [`cl_csail2019_defines.vh`](../aws/cl_csail2019/design/cl_csail2019_defines.vh): `MOD_BITS=3072`, `FOLD_FACTOR=6`, `TABLE_CHUNK_W=9`, `READ_PHASES=4`, `TABLE_ROM_MODE=0`, **`CYC_PER_ITER=75`**, `CSAIL_USE_CORE_MMCM=1`, **`CLK_CFG_ID=1` (200.0 MHz `clk_core`, `2.67M sq/s`)** (`3,121 DSP48E2`, `387 URAM288`). Run 10 on AWS EC2 F2 Small Shell (`XCVU47P`) proved **`214.7 MHz` effective $F_{\max}$** (`WNS=-0.657 ns @ 250 MHz`, `WHS=+0.008 ns`); Run 14 met timing at `200 MHz` (`WNS=+0.019 ns`, `WHS=+0.010 ns`).

## 1. Problem Specification

The MIT **CSAIL 2019** time-lock puzzle requires computing:

$$w = 2^{2^t} \pmod n$$

via strictly sequential repeated modular squaring:

- **Initial value:** $W(0) = 2$
- **Recurrence:** $W(i+1) = W(i)^2 \bmod n$
- **Modulus width:** $N = 3072\text{ bits}$ ($n = p \cdot q$, composite RSA-style modulus)
- **Iteration count:** $t = 2^{56} = 72{,}057{,}594{,}037{,}927{,}936$
- **Milestone checkpoints:** $t = 2^k$ for $28 \le k < 56$

Because each step depends on the output of the previous step, multiple squarings cannot be parallelized across engines. The sole hardware performance objective is minimizing the wall-clock latency per squaring:

$$T_{\text{sq}} = N_{\text{cyc}} \cdot T_{\text{clk}}$$

where $N_{\text{cyc}}$ is the loop initiation interval (cycles per iteration) and $T_{\text{clk}} = 1 / F_{\max}$ is the core clock period.

---

## 2. Target Platform (AWS EC2 F2 / AMD `XCVU47P`)

### 2.1 Device Resource Profile

AWS EC2 F2 instances expose an AMD Virtex UltraScale+ HBM **`XCVU47P`** FPGA partitioned into three stacked-silicon interconnect (SSI) Super Logic Regions (`SLR0`, `SLR1`, `SLR2`):

| Resource | Raw `XCVU47P` Total | Notes for CSAIL 2019 Solver |
| --- | --- | --- |
| System Logic Cells / LUTs | ~2.85M cells (~1.30M LUTs) | Used for compressor trees, limb normalization, and control |
| `DSP48E2` Slices | 9,024 | Native $27 \times 18$ signed ($26 \times 17$ unsigned) multipliers + 48-bit post-adder |
| Block RAM (`RAMB36E2`) / UltraRAM | On-chip BRAM36 + URAM288 | Stores precomputed modular reduction lookup tables |
| HBM2 | 16 GB integrated | Unused by core solver (zero external memory traffic in hot loop) |

### 2.2 Shell Configuration (`Small Shell`)

We target the **AWS F2 `Small Shell`** (`--mode small_shell` in `aws_build_dcp_from_cl.py`):

- Retains roughly **88%** of raw `XCVU47P` resources for Custom Logic (`~7,940` `DSP48E2` slices and `~1.14M` LUTs), compared to ~80% in the `XDMA Shell`.
- Omits the hard/soft XDMA DMA engine, freeing critical top-SLR (`SLR2`) routing and logic capacity for chip-wide 3072-bit datapaths.
- Host communication uses only the **OCL AXI-Lite (BAR0)** register interface (located in `SLR1` on the Small Shell); all unused shell interfaces (`PCIS`, `PCIM`, `DDR`, `HBM`, `SDA`) are cleanly tied off.

### 2.3 Clocking, Reset & 3-SLR Partitioning

- **Dual-Domain Clocking (`clk_main_a0` 250 MHz + `clk_core` 200 MHz):** On AWS EC2 F2 (`f2` branch), `clk_main_a0` is fixed at **250 MHz** across clock recipes `A0`/`A1`/`A2`, while `clk_hbm_ref` is fixed at **100 MHz**. By default (`CSAIL_USE_CORE_MMCM=1`), [`cl_core_clk_gen.sv`](../aws/cl_csail2019/design/cl_core_clk_gen.sv) instantiates a self-locking `MMCME4_ADV` (`100 MHz × 12 / 6 = 200.0 MHz`) driven by `clk_hbm_ref` so no runtime `AWS_CLK_GEN` / SDA programming is required on `f2.6xlarge`. An independent-channel toggle-handshake bridge ([`axi_lite_cdc_bridge.sv`](../aws/cl_csail2019/design/axi_lite_cdc_bridge.sv), 3-FF `ASYNC_REG` synchronizers) bridges BAR0 OCL AXI4-Lite (`clk_main_a0`) to the solver core (`clk_core`), bounded by `set_max_delay -datapath_only 3.500` in [`cl_timing_user.xdc`](../aws/cl_csail2019/build/constraints/cl_timing_user.xdc). Setting `CSAIL_USE_CORE_MMCM=0` runs directly on `clk_main_a0` (250 MHz, `CLK_CFG_ID=0`).
- **Synchronous Reset Discipline:** A 2-FF `rst_main_n_sync` synchronizer in [`cl_csail2019.sv`](../aws/cl_csail2019/design/cl_csail2019.sv) (declared *before* `unused_ddr_template.inc`, which references it) gates `rst_main_n_sync & locked` into a 2-FF `clk_core` reset synchronizer (`rst_core_n`) inside `cl_core_clk_gen.sv`, driving `u_ocl_regs` and a kept synchronous reset fanout register (`rst_n_core_q`) in [`csail2019_ocl_top.sv`](../aws/cl_csail2019/design/csail2019_ocl_top.sv). All core, wrapper, `DSP48E2`, and table-staging flip-flops use **synchronous resets** (`always_ff @(posedge clk)`) to avoid global async `CLR` recovery violations across SLRs and unlock `DSP48E2` `PREG = 1` packing.
- **3-SLR Spatial Bit-Slice Partitioning ([`small_shell_cl_pnr_user.xdc`](../aws/cl_csail2019/build/constraints/small_shell_cl_pnr_user.xdc)):** Splitting residue tables **vertically by 72-bit output bit slice** keeps all URAM outputs for each column `j` inside the same SLR as its `col_compressor`, aligned to exact **144-bit / 9-limb** SLR boundaries (`387 URAM288` at `READ_PHASES=4`):

  | Pblock | Clock Regions (Small Shell Legal Bounds) | `URAM288` Slices | Co-Located Modules & Replicated State (`3072b, M=6, p=4`) |
  | --- | --- | --- | --- |
  | `pblock_CL_SLR0` | Non-static CRs & partial-CR bounds in `SLR0` | `gen_slice[0..13]` (`126` / `320`) | `gen_col[0..62].u_col_sum` (+ leaf `CARRY8`), cols `0..62` regs, `gen_tile[0..10]`, `state_slr0_q`, `wr_stage_slr0_q` |
  | `pblock_CL_SLR1` | Non-static CRs & partial-CR bounds in `SLR1` (`SNAPPING_MODE ON`) | `gen_slice[14..27]` (`126` / `320`) | `u_ocl_regs`, `u_ocl_cdc`, `gen_col[63..125].u_col_sum` (+ leaf `CARRY8`), cols `63..125` regs, `gen_tile[11..20]`, `state_mid_q`, `state_slr1_q`, `wr_stage_slr1_q` |
  | `pblock_CL_SLR2` | `CLOCKREGION_X0Y8:CLOCKREGION_X7Y11` | `gen_slice[28..42]` (`135` / `320`) | `gen_col[126..191].u_col_sum` (+ leaf `CARRY8`), cols `126..191` regs, `gen_tile[21..47]`, `u_top_mul`, `state_slr2_q`, `wr_stage_slr2_q` |

  Constraints anchor **hierarchical module instances** (`u_col_sum`, `u_lo_sum`, `u_hi_sum`, `u_mul`, `u_ocl_regs`, `u_ocl_cdc`) plus companion leaf `CARRY8` anchors under `gen_col[...].u_col_sum/.*` so Vivado cannot lift a `CARRY8` out of `u_col_sum` and split carry chains across SLR pblocks (as seen on `gen_col[179]` in Run 10). `u_clk_core_gen` remains unconstrained inside parent `pblock_CL` so Vivado selects the optimal CMT column for `clk_hbm_ref`. Exact non-static CR and partial-CR bounds match AWS F2 HDK's `cl_dram_hbm_dma` Small Shell constraints to avoid `HDPR-23` overlap with static shell regions.

---

## 3. Number Representation & `DSP48E2` Mapping

### 3.1 Redundant Polynomial Limb Format

To eliminate 3072-bit carry-propagation chains inside the sequential loop, the solver maintains the state $X \equiv W(i) \pmod n$ in a **redundant unsigned polynomial limb representation**:

$$X = \sum_{j=0}^{L-1} x_j \cdot 2^{j \cdot w}$$

with:

- **Base radix width:** $w = 16\text{ bits}$
- **Redundancy bits per limb:** $r = 1\text{ bit}$, giving **17-bit unsigned limbs** $x_j \in [0, 2^{17} - 1]$
- **Nominal limb count:** $L = 193$ limbs ($192$ base limbs covering $192 \times 16 = 3072$ bits, plus $1$ guard limb providing $16$ guard bits above $N = 3072$)

### 3.2 Native 1:1 `DSP48E2` Fit

Unlike Intel Agilex DSPs ($27 \times 27$), AMD `DSP48E2` slices provide a **$27 \times 18$ signed** multiplier (`A[26:0] * B[17:0]`). By zero-extending each 17-bit unsigned limb (`{1'b0, x_j}` on `B` and `{10'b0, x_i}` on `A`), every limb product $x_i \cdot x_j$ fits **1:1 inside a single `DSP48E2`** without multi-DSP tiling or signed/unsigned correction logic. Using synchronous reset in [`limb_mul_dsp48.sv`](../rtl/primitives/limb_mul_dsp48.sv) allows Vivado to pack the output register directly into the DSP slice (**`(A*B)'`, `PREG = 1`**) across all `3,121` `DSP48E2` instances, eliminating DSP-to-fabric flip-flop nets.

### 3.3 Guard-Limb Non-Overflow Invariant

Rather than performing a costly 3072-bit full-width comparison and subtraction $X - n$ on every squaring iteration, the datapath bounds $X < 2^{L \cdot w}$ (with $L = 193$, $L \cdot w = 3088 > 3072$) via Horner window table reduction of all upper limbs/bits above bit $N$. Canonical reduction $W(k) \bmod n \in [0, n-1]$ is performed once in host software whenever a checkpoint or final result is read out. The analytical non-overflow closure proof in [`model/solver_model.py`](../model/solver_model.py) establishes that for any valid input limbs $x_j \le 2^{17}-1$, reduced output limbs remain strictly $\le 65{,}609$ ($M=6$) or $\le 65{,}641$ ($M=4$), well below `limb_max` $= 131{,}071$, with guard limb $\le 106$.

---

## 4. Solver Microarchitecture

Following the **Gribok–Pasca–Langhammer (FPGA '23)** architecture adapted for `XCVU47P`, the solver pairs a **multi-cycle symmetric column-paired squarer** with **1-cycle-offset overlapped Horner table reduction**. It keeps the paper's redundant digits, most-significant-first multi-cycle schedule and overlapped reduction, but reduces through a chain of URAM table lookups where the paper multiplies by precomputed constants in DSPs; the [design review](design_review.md) compares the two.

### 4.1 Folding Factor Trade-Off ($M \in \{4, 6\}$)

A full schoolbook square over $L = 193$ limbs requires:

$$P_{\text{total}} = \frac{L(L + 1)}{2} = \frac{193 \times 194}{2} = 18{,}721 \text{ distinct limb products}$$

where diagonal terms $x_i^2$ contribute weight $1$ and off-diagonal terms $x_i x_j$ ($i < j$) exploit squaring symmetry $2 x_i x_j$ via a wiring-only 1-bit left shift before accumulation.

To balance `DSP48E2` demand across all $M$ cycles, cycle $m \in \{0, \dots, M-1\}$ pairs a high-order window $H_m$ (columns $k \in [L_{\text{base}} + d_0, L_{\text{base}} + d_0 + K_L - 1]$, plus column $2 L_{\text{base}}$ on $m = 0$) with its complementary low-order window $L_m$ (columns $k \in [d_0, d_0 + K_L - 1]$), where $K_L = L_{\text{base}} / M$ and $d_0 = (M - 1 - m) K_L$ steps high-to-low:

| Configuration | `FOLD_FACTOR` ($M$) | Window $K_L$ | `DSP48E2` / Cycle | % of Small Shell DSPs (~7,940) | Expected Trade-Off |
| --- | --- | --- | --- | --- | --- |
| Unfolded (infeasible) | 1 | 192 | 18,721 | >235% | Exceeds `XCVU47P` capacity |
| Aggressive Folding | 4 | 48 | 4,680–4,681 | ~59% | Fewer cycles/iter; tighter SLR routing & lower $F_{\max}$ |
| Balanced Folding (built) | 6 | 32 | 3,120–3,121 | ~39% | Comfortable routing headroom across 3 SLRs; higher $F_{\max}$ |

Both $M = 4$ and $M = 6$ are supported via the compile-time parameter `FOLD_FACTOR` so Vivado OOC synthesis determines which achieves lower $T_{\text{sq}} = N_{\text{cyc}} \cdot T_{\text{clk}}$. Only $M = 6$ has been built for F2; the FPGA '23 paper itself splits each multiplication into 8 iterations.

### 4.2 6-Stage Pipelined Squarer, Per-SLR State Replication & Overlapped Horner Schedule

To prevent 3,281-bit operand broadcast across SLRs and keep combinational adder depths to ≤3 logic levels:

- **Per-SLR replicated operand banks ([`csail2019_solver_core.sv`](../rtl/core/csail2019_solver_core.sv)):** An `SLR1`-hub `state_mid_q` bank captures registered `red_acc_q` (pure FF-to-FF during `PH_STATE_NORM`), then broadcasts one hop to three identical per-SLR banks (`state_slr0_q`, `state_slr1_q`, `state_slr2_q`, marked `equivalent_register_removal = "no"`, `shreg_extract = "no"`, `dont_touch = "true"` to preserve exact `3,281` FFs/bank and prevent DSP `A1/B1` absorption or merging across SLRs). The banks are free-running copies with no clock enable. Each squarer tile reads strictly from its local SLR copy (`limbs_in_slr0/1/2`), and nothing else reads them; host readback reads `state_mid_q` locally in `SLR1`.
- **Pre-scaled `PRESCALED_A` DSP multipliers ([`limb_mul_dsp48.sv`](../rtl/primitives/limb_mul_dsp48.sv)):** Compile-time `P_DBL` symmetry scaling shifts operand `A` at elaboration time instead of runtime muxing, eliminating dynamic `dbl` shift LUTs ahead of all `3,120` `DSP48E2` inputs (`-14.6%` LUTs on `small256` OOC synth).
- **6-stage pipelined squarer ([`squarer_slice.sv`](../rtl/core/squarer_slice.sv)):** Per-SLR slice-select registers with `max_fanout = 128` (`slice_m_slr{0,1,2}_q`) drive all tiles in lockstep while keeping fanout bounded. Every stage is free-running (no clock enables); the solver core samples the results on a fixed schedule:
  1. **Stage 0 (2-cycle path):** Local `slice_m_slr*_q` → static $M$-to-1 operand muxes from local SLR state copy → `AREG/BREG` input registers inside [`limb_mul_dsp48.sv`](../rtl/primitives/limb_mul_dsp48.sv).
  2. **Stage 1:** `DSP48E2` multiply → `PREG` output register.
  3. **Stage 2:** Stage 1 of 2-stage [`col_compressor.sv`](../rtl/primitives/col_compressor.sv) (`PIPE_STAGES = 2`, `16 → 4 → 1`).
  4. **Stage 3:** Stage 2 of `col_compressor` (`4 → 1`).
  5. **Stage 4–5:** Final sum → 3-digit `(a, b, d)` split → local neighbor sum (`lo_next`/`hi_next`) → registered `hi_limbs_q`/`lo_limbs_q`.
- **Multi-phase Horner reducer ([`horner_reducer.sv`](../rtl/core/horner_reducer.sv)):** On reduction step $m$, `vp_m` routes through an `SLR1` hub (`vp_prep` → `vp_dist`) and indexes the 9 TDP `URAM288` banks over `READ_PHASES = 4` cycles:
  `rd_en` → `oreg_en` → `sum_s1_en` (Stage 1 of 2-stage `u_col_sum`, `10 → 4 → 1`, cutting `URAM → grp1_sum_q` from `7–8` to `3` logic levels) → `sum_s2_en` (Stage 2 `4 → 1`) → `acc_sum_en` (`partial_col_q` accumulation) → `acc_norm_en` (1-limb local carry normalization into `acc_q`). `sum_s1_en`/`sum_s2_en` only time the accumulation; the `u_col_sum` registers themselves are free-running, as are `a_lo_q` and the `vp_m_slr1_q` hub.
- **Pure FF-to-FF state handoff (`PH_STATE_NORM` + `PH_STATE_DIST`):** `PH_STATE_NORM` captures registered `red_acc_q` into `state_mid_q` in `SLR1` (resetless); `PH_STATE_DIST` fans `state_mid_q` out one hop to `state_slr{0,1,2}_q`; `PH_STATE_SETTLE` then waits one cycle before squaring resumes.
- **2-cycle Stage 0 paths:** [`cl_timing_user.xdc`](../aws/cl_csail2019/build/constraints/cl_timing_user.xdc) gives `slice_m_slr*_q` and `state_slr*_q` two `clk_core` cycles to reach the Stage 0 registers. This is safe because each slice select is loaded `READ_PHASES + 1` cycles before its operands are used, and `PH_STATE_SETTLE` gives the first slice a second cycle after the state changes. Simulation cannot see a timing exception, so `squarer_slice.sv` models it: in simulation, Stage 0 captures inverted inputs for one cycle after either source changes. A schedule that samples too early then fails the normal test suites.

Total loop latency per sequential squaring:

$$N_{\text{cyc}} = M \cdot (\text{READ\_PHASES} + 7) + 9$$

For the locked 3072-bit default (`M = 6`, `READ_PHASES = 4`), **`CYC_PER_ITER = 75` cycles/squaring** (`~2.67M sq/s` at **200.0 MHz** `clk_core`, or `~3.33M sq/s` at 250 MHz).

### 4.3 True Dual-Port `URAM288` Table-Based Modular Reduction

Each $(w+1)$-bit limb $V'_m[u]$ ($u = 0 \dots K_L + 2$) is split into $c$-bit lookup chunks ($c = 9$ nominal: 9-bit `[8:0]` + 8-bit `[16:9]`). Each table $T_{u,p}$ stores the precomputed 3072-bit residue:

$$T_{u,p}[v] = \left(v \cdot 2^{N + u \cdot w + \text{off}_p}\right) \bmod n, \qquad v \in [0, 2^{\text{width}_p} - 1]$$

encoded in 16-bit canonical limb format. [`reduction_table_bank.sv`](../rtl/primitives/reduction_table_bank.sv) packs **`SLOTS_PER_BANK = 2 * READ_PHASES`** tables into each single-clock **True Dual-Port (`tdp_ram_slice.sv`)** bank with 2-cycle synchronous read latency (`OREG_A/B` hard output registers), slicing each 3072-bit entry across **`43` × 72-bit `URAM288`** primitives:

| `FOLD_FACTOR` ($M$) | `reduce_limbs` ($K_L+3$) | Tables ($c=9$) | `READ_PHASES` | TDP Banks | `URAM288` (`banks × 43`) | % of `XCVU47P` (`960`) | `CYC_PER_ITER` |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **`6` (built)** | `35` | `70` | **`4`** | **`9`** | **`387`** (`126 / 126 / 135`) | **`40.3%`** (exact `4096×72` depth) | **`75`** |
| `6` | `35` | `70` | `3` | `12` | `516` (`168 / 168 / 180`) | `53.8%` | `69` |
| `6` | `35` | `70` | `2` | `18` | `774` (`252 / 252 / 270`) | `80.6%` | `63` |
| `4` | `51` | `102` | `4` | `13` | `559` (`182 / 182 / 195`) | `58.2%` | `53` |
| `4` | `51` | `102` | `3` | `17` | `731` (`238 / 238 / 255`) | `76.1%` | `49` |
| `4` | `51` | `102` | `2` | `26` | `1,118` | `116.5%` (exceeds device) | `45` |
| `3` (not simulated) | `67` | `134` | `4` | `17` | `731` (`238 / 238 / 255`) | `76.1%` | `42` |

The split in brackets is `SLR0 / SLR1 / SLR2`: the floorplan puts URAM bit slices 0–13 in `SLR0`, 14–27 in `SLR1` and 28–42 in `SLR2`, so each bank uses 14 / 14 / 15 blocks. Up to `READ_PHASES = 4`, a bank fits one `URAM288` deep (`8 × 512 = 4,096` entries at 4 phases); more phases would need two blocks per slice, so they cost URAM instead of saving it. All rows pass the model's bound proof, but only the first has been built; the [design review](design_review.md) estimates what the others would gain.

Two compile-time table modes are supported via `TABLE_ROM_MODE`:

- **`TABLE_ROM_MODE = 0` (Default — Runtime-Loadable Memory):** Port A supports AXI4-Lite writes while the core is `IDLE` (and serves reads during `RUN`); Port B is read-only during `RUN`. Allows testing small moduli, synthetic edge cases, and milestone restarts without rebuilding the AWS AFI.
- **`TABLE_ROM_MODE = 1` (Compile-Time ROM):** Initializes tables from `.mem` files generated by `model/gen_vectors.py --export-tables` for fixed CSAIL 2019 $n$, eliminating write-port routing for final production timing closure.

### 4.4 Core SystemVerilog Parameters

| Parameter | Core Default (`csail2019_pkg.sv`) | F2 Production (`cl_csail2019_defines.vh`) | Description |
| --- | --- | --- | --- |
| `MOD_BITS` | `3072` | `3072` | Modulus bit width $N$ |
| `LIMB_W` | `16` | `16` | Base radix bit width $w$ |
| `REDUNDANT_BITS` | `1` | `1` | Extra redundancy bits $r$ per limb (17-bit total limb) |
| `NUM_LIMBS` | `193` | `193` | $\lceil N / w \rceil + 1$ guard limb |
| `FOLD_FACTOR` | `6` | `6` | Multi-cycle folding factor $M \in \{4, 6\}$ |
| `TABLE_CHUNK_W` | `9` | `9` | Reduction lookup chunk width $c$ (512- + 256-entry tables per limb) |
| `READ_PHASES` | `1` | `4` | Multi-phase TDP reads per Horner step (`8` tables/bank at `p=4`) |
| `TABLE_ROM_MODE` | `0` | `0` | `0`: runtime-loadable memory; `1`: compile-time initialized ROM |
| `CSAIL_USE_CORE_MMCM` | N/A | `1` | `1`: self-locking 200 MHz `clk_core` MMCM from `clk_hbm_ref` + async CDC; `0`: direct `clk_main_a0` |
| `CLK_CFG_ID` | `0` | `1` | `0`: 250 MHz, `1`: 200 MHz, `2`: 187.5 MHz, `3`: 125 MHz |
| `CYC_PER_ITER` | derived | `75` | `FOLD_FACTOR * (READ_PHASES + 7) + 9` cycles per squaring |

---

## 5. AWS F2 Shell & Host Control Interface (`aws/cl_csail2019/`)

### 5.1 Shell Boundary & Tie-Offs

[`aws/cl_csail2019/design/cl_csail2019.sv`](../aws/cl_csail2019/design/cl_csail2019.sv) instantiates [`csail2019_ocl_top`](../aws/cl_csail2019/design/csail2019_ocl_top.sv) (which binds [`csail2019_ocl_regs`](../aws/cl_csail2019/design/csail2019_ocl_regs.sv) to [`csail2019_solver_core`](../rtl/core/csail2019_solver_core.sv)) and connects only:

- `ocl_cl_*` / `cl_ocl_*` (32-bit AXI4-Lite slave on BAR0, clocked by `clk_main_a0` @ 250 MHz, bridged to `clk_core` @ 200 MHz via `axi_lite_cdc_bridge` when `CSAIL_USE_CORE_MMCM=1`)
- `clk_main_a0` (250 MHz), `clk_hbm_ref` (100 MHz reference for `cl_core_clk_gen` `MMCME4_ADV`), `rst_main_n` (synchronized via a 2-FF active-low bridge declared before `unused_ddr_template.inc`), `cl_sh_id0`/`cl_sh_id1` (`0xF019_1D0F` / `0x1D51_FEDC`), and 2-FF synchronized `cl_sh_status_vled`.

Unused interfaces (`FLR`, `DDR`, `SDA`, `DMA_PCIS`, `PCIM`, `APPPF_IRQ`) are tied to valid inactive defaults via AWS F2 HDK `unused_*_template.inc` includes (`unused_sh_bar1_template.inc` does not exist on F2; remaining `cl_ports.vh` outputs including `cl_sh_status0/1/2`, extra `cl_sh_pcim_*`, virtual JTAG `tdo`, HBM APB monitors, and direct PCIe EP/RP outputs are tied off explicitly in `cl_csail2019.sv`). Inside [`csail2019_ocl_regs.sv`](../aws/cl_csail2019/design/csail2019_ocl_regs.sv), `core_start`, `core_resume`, and `core_soft_reset` are **registered 1-cycle pulses** so control status bits such as `tables_loaded_q` never drive combinational datapath cones across SLRs.

### 5.2 OCL AXI-Lite Register Map (BAR0)

All registers are 32-bit word-aligned (`addr[11:2]`). Multi-word 64-bit counters latch atomically when reading `_LO` (capturing `CURR_ITER_HI` into a shadow register) or when the solver is `PAUSED`/`IDLE`/`DONE`.

| Byte Offset | Name | Access | Description |
| --- | --- | --- | --- |
| `0x0000` | `CTRL` | RW | `[0]` `START` (W1P, gated by `TABLES_LOADED \|\| ROM_MODE`), `[1]` `PAUSE_REQ` (RW sticky level; auto-cleared on `START`/`RESUME`/`SOFT_RESET`), `[2]` `RESUME` (W1P), `[3]` `SOFT_RESET` (W1P) |
| `0x0004` | `STATUS` | RO | `[1:0]` `STATE` (`0=IDLE`, `1=RUN`, `2=PAUSED`, `3=DONE`), `[2]` `TABLES_LOADED` (preserved across `SOFT_RESET`), `[3]` `ROM_MODE`, `[4]` `PAUSE_REQ` |
| `0x0008` | `BUILD_ID` | RO | `{8'hC5, 4'h1, FOLD_FACTOR[3:0], NUM_LIMBS[7:0], READ_PHASES[3:0], TABLE_CHUNK_W[3:0]}` |
| `0x000C` | `CLK_CFG` | RO | `{MOD_BITS[11:0], CYC_PER_ITER[7:0], LIMB_W[4:0], REDUNDANT_BITS[2:0], CLK_CFG_ID[3:0]}` (`CLK_CFG_ID`: `0=250 MHz`, `1=200 MHz`, `2=187.5 MHz`, `3=125 MHz`) |
| `0x0010` | `TARGET_ITER_LO` | RW | Lower 32 bits of target iteration count $t$ (write only when `IDLE`/`DONE`) |
| `0x0014` | `TARGET_ITER_HI` | RW | Upper 32 bits of target iteration count $t$ (write only when `IDLE`/`DONE`) |
| `0x0018` | `CURR_ITER_LO` | RO | Lower 32 bits of completed squaring count $i$ (latches `CURR_ITER_HI`) |
| `0x001C` | `CURR_ITER_HI` | RO | Upper 32 bits of latched squaring count $i$ |
| `0x0020` | `CHKPT_INT_LO` | RW | Auto-pause checkpoint interval lower 32 bits (`0` = disabled; write when `!= RUN`) |
| `0x0024` | `CHKPT_INT_HI` | RW | Auto-pause checkpoint interval upper 32 bits (write when `!= RUN`) |
| `0x0028` | `TABLE_SEL` | RW | Reduction table index $k$ (ignored when `TABLE_ROM_MODE = 1`) |
| `0x002C` | `TABLE_ADDR` | RW | Table entry index $v \in [0, 2^c - 1]$ |
| `0x0030` | `TABLE_WORD_IDX` | RW | Limb/word index within the 3072-bit table entry |
| `0x0034` | `TABLE_WDATA` | RW | Word write data for selected table entry (auto-writes & increments when `TABLE_CMD.AUTO_INC_EN = 1`) |
| `0x0038` | `TABLE_CMD` | RW | `[0]` Write strobe (W1P), `[1]` Mark tables valid/commit (W1P), `[2]` `AUTO_INC_EN` (RW sticky) |
| `0x0400`–`0x07FC` | `STATE_LIMB[0..NUM_LIMBS-1]` | RW | `NUM_LIMBS` words (`[LIMB_BITS-1:0]`; `0x0400`–`0x0700` for 193 limbs); RW in `IDLE`, RO in `PAUSED`/`DONE`. Undefined after reset until the host writes every limb |

### 5.3 Host Checkpointing Flow (`sw/`)

1. Host loads precomputed reduction tables via `TABLE_*` (if `TABLE_ROM_MODE = 0`), writes initial $W(0)$ limbs into `STATE_LIMB[0..192]`, configures `TARGET_ITER` and `CHKPT_INT`, and pulses `CTRL.START`.
2. Either via `CHKPT_INT` auto-pause or host-initiated `CTRL.PAUSE_REQ`, the solver halts cleanly on an iteration boundary (`STATUS.STATE == PAUSED`).
3. Host reads `CURR_ITER_LO/HI` and `STATE_LIMB[0..192]`, reconstructs $W(i) = \sum x_j 2^{16j} \bmod n$, persists the checkpoint to disk, and optionally spot-checks recent steps in software before pulsing `CTRL.RESUME`.

---

## 6. Verification, Timing Closure Progression & Bring-Up Status

1. **Golden Reference Model (`model/`):** **Done** (`6/6` `unittest` pass) — bit-exact redundant-limb squaring + Horner reduction, analytical non-overflow closure proof, and vector/table export.
2. **Core, OCL & CDC RTL Simulation (`rtl/`, `sim/`, `aws/cl_csail2019/verif/`):** **Done** — Verilator 5.032 and Vivado 2026.2 `xsim` pass (`0` errors, `0` warnings) across `tiny128`/`small256`, `TABLE_ROM_MODE = 0/1`, `READ_PHASES = 1/2/4`, async 250 MHz ↔ 200 MHz CDC (`tb_axi_lite_cdc_bridge`), and `cl_csail2019.sv` lint.
3. **Host Runtime Software (`sw/` + `aws/cl_csail2019/software/runtime/`):** **Done** — C11 BAR0 runtime library (`MOCK=1` passes under GCC and Clang with `-Wall -Wextra -Werror`) and stdlib-only Python orchestrator (`unittest` pass including `ctypes` FFI and `CLK_CFG_ID` frequency decoding).
4. **Local Vivado OOC Synthesis & P&R (`xcvu47p-fsvh2892-2-e`):** **Done** — `small256` with `PRESCALED_A` and 2-stage `col_compressor` drops LUTs `-14.6%` (`8,514 → 7,267`) with `WNS = +2.127 ns` (`533.9 MHz`); `cl_csail2019` OOC synth confirms self-locking `MMCME4_ADV` derives `5.000 ns` (`200 MHz`) with `0` user XDC warnings.
5. **AWS F2 Small Shell 3072-bit Timing Closure Progression (Runs 1–10 at `250 MHz` `clk_main_a0`; Run 11 onward at `200 MHz` `clk_core`):**

   | Run Tag | Key Architectural / Constraint Change | `post_opt` WNS | `post_place` WNS | `post_phy_opt` WNS | `post_route` WNS | Notes |
   | --- | --- | --- | --- | --- | --- | --- |
   | `2026_12_20-004056` | Run 1 baseline (`M=6, p=2, 774 URAM`) | `-15.703 ns` | `-13.045 ns` | `-12.335 ns` | — | Initial multi-SLR bring-up |
   | `2026_12_20-162733` | Run 2 | `-1.279 ns` | `-7.285 ns` | `-7.010 ns` | — | Congestion-limited placement |
   | `2026_12_20-225026` | Run 3 | `-6.851 ns` | `-6.389 ns` | `-5.885 ns` | — | Pipelining iteration |
   | `2026_12_21-020321` | Run 4 | `-2.172 ns` | `-6.706 ns` | `-6.661 ns` | `-10.817 ns` | Full routed baseline DCP |
   | `2026_12_21-160117` | Run 5 | `-3.919 ns` | `-4.656 ns` | `-4.462 ns` | — | `p=3` / SLR1 hub tuning |
   | `2026_12_21-185014` | Run 6 | `-3.919 ns` | `-2.996 ns` | `-2.867 ns` | `-6.730 ns` | `516 URAM288` routed DCP |
   | `2026_12_21-234706` | Run 7 | `-1.893 ns` | `-2.885 ns` | — | — | Stopped early after place |
   | `2026_12_22-040255` | Run 8 | `-0.153 ns` | `-1.316 ns` | `-1.179 ns` | — | Pre-Run 9 banking tuning |
   | `2026_12_22-084022` | Run 9 (`p=4, 387 URAM, PH_STATE_NORM`) | `-0.153 ns` | `-0.822 ns` | `-0.433 ns` | `-1.479 ns` | `182.5 MHz`, `WHS=+0.010 ns` |
   | `2026_12_22-125905` | Run 10 (`PRESCALED_A`, 2-stage `col_compressor`, `max_fanout`) | **`+0.711 ns` (MET)** | `-0.951 ns` | `-0.879 ns` | **`-0.657 ns`** | **`214.7 MHz` $F_{\max}$**, `WHS=+0.008 ns`, `TNS=-10,800.7 ns`, `45,015/587,865` failing EP (routing-only) |
   | `2026_12_29-171947` | Run 12 (`200 MHz` `clk_core`, `USER_CLOCK_ROOT=X3Y5`, commit `12473b0`) | `+0.711 ns` (MET) | `+0.523 ns` (MET) | `+0.523 ns` (MET) | **`-0.272 ns`** | `189.7 MHz` $F_{\max}$, `WHS=+0.007 ns`, `TNS=-854.6 ns`, `7,560/593,323` failing EP |
   | `2026_12_29-211339` | Run 13 (free-running 2-stage `col_compressor`, resetless `state_mid_q`, commit `d86e87c`) | `+0.711 ns` (MET) | `+0.502 ns` (MET) | `+0.502 ns` (MET) | **`-0.171 ns`** | `193.4 MHz` $F_{\max}$, `WHS=+0.006 ns`, `TNS=-154.4 ns`, `2,477/500,852` failing EP |
   | `2026_12_30-014322` | Run 14 (2-cycle squarer inputs, fewer clock enables, 75-cycle loop, commit `e29b678`) | `+0.711 ns` (MET) | `+0.501 ns` (MET) | `+0.501 ns` (MET) | **`+0.019 ns` (MET)** | **`200 MHz` closed**, `WHS=+0.010 ns`, `TNS=0`, `0/477,633` failing EP |

   Run 11 (first `200 MHz` build) also failed; its slack figures were not recorded here.

   **Run 12 failure breakdown (share of TNS):** pipeline enables → `CE` pins `46%`, operand select → `DSP48E2` inputs `24%`, resets `8%`, other `22%`. SLR crossings are only about `5%`. The failing enable and reset paths are almost all pure routing, with router congestion up to level 7.

   **Run 13 failure breakdown (share of TNS):** operand select → `DSP48E2` inputs `42%`, remaining enables → `CE` pins `28%`, `state_mid_q` load/write `9%`, `URAM288` pins `4%`, resets `2%`, other `14%`. Router congestion was still level 6 (wiring) and level 7 (timing), as in Run 12.

   **Slower clock on the Run 13 routing:** changing only the `clk_core` MMCM `CLKOUT0` divider from `6.000` to `6.250` (`192.0 MHz`) gives `WNS=+0.037 ns` and `WHS=+0.006 ns` in timing analysis. That checkpoint is packaged as `2026_12_30-011756` (RTL commit `d86e87c`, 74-cycle loop, `2.59M sq/s`). Its AFI is `afi-06c2f8405c775da2c` (`agfi-0878cb34e74daa13c`, `us-east-1`). It has not run on hardware. `CLK_CFG_ID` is compiled in as `1`, so software reports this image as `200 MHz` and overstates its estimated rate by 4%.

   It was made without a new place and route: open the Run 13 post-route checkpoint, set `CLKOUT0_DIVIDE_F` to `6.250` on `u_clk_core_mmcm`, re-run setup, hold and route checks, write it as `cl_csail2019.<new tag>.post_route.dcp`, then run the HDK's `aws_build_dcp_from_cl.py --package-only` with the new tag.

   **Changes made for Run 14.** The failure counts are estimates: before the RTL was written, each change was modelled with timing exceptions on the Run 13 routed checkpoint, cumulatively:

   | Change | Cycles per squaring | Failing EP | TNS |
   | --- | --- | --- | --- |
   | Run 13 as routed | 74 | `2,477` | `-154.3 ns` |
   | Remove redundant enables (`en_s1/2/3`, `vp_prep`, `state_dist` → `CE`) | 74 | `1,809` | `-104.5 ns` |
   | Time `slice_m_slr*_q` paths as 2 cycles | 74 | `1,204` | `-68.3 ns` |
   | Re-register the host `STATE_LIMB` write path, and split `state_load` into 32 copies (not modelled) | 74 | `1,026` | `-55.6 ns` |
   | Add `PH_STATE_SETTLE` so `state_slr*_q` → `DSP48E2` paths get 2 cycles | 75 | `312` | `-19.7 ns` |

   The model could not show timing closing: its worst path stayed at `-0.170 ns` (`state_mid_q` → `state_slr0_q`) in every row. The new place and route in Run 14 brought that path to `+0.029 ns`.

   **Run 14 result:** timing is met with `+0.019 ns` of setup slack, so small RTL changes could reopen it. The tightest paths are the table-write commit address into `URAM288`, `slice_m_pre` → `slice_m` replicas, and `state_mid_q` → `state_slr0_q`. The worst router congestion dropped from level 6 to 5 for global wiring; northbound long wires are still at level 7. On the routed design, the 2-cycle exception reaches only the Stage 0 registers.

6. **AWS F2 Small Shell 200 MHz DCP / AFI Build & Bring-Up:** **Done** — Run 14 is a clean 200 MHz `BuildAll` that meets timing (`CSAIL_USE_CORE_MMCM=1`, companion `CARRY8` pblock anchors, `SSI_SpreadSLLs / Explore / Explore`). Its AFI `afi-0be1f3e2b138de01e` (`agfi-0ddd30d12d3c8ac7a`, `us-east-1`) passed every check in two runs on an `f2.6xlarge` on 2026-12-31, the first with a synthetic modulus and the second with the published CSAIL 2019 modulus:

   | Check on the card | Result |
   | --- | --- |
   | Registers, C self-test, 64-squaring smoke test with 4 spot checks | Pass |
   | `268,435,456` (2^28) squarings, and the values at 2^20, 2^24, 2^26 and 2^27 | Equal to values computed separately in software |
   | First puzzle milestone, $2^{2^{28}} \bmod n$ with the published $n$ | Equal to the software value (hex `7ad9f2d9ad629cdb`…`fc2f1709dc8548f2`) |
   | Another synthetic 3072-bit modulus, `10,000,000` squarings | Equal to the software value |
   | Pause after about 53 million squarings, run another modulus, then resume to 2^27 | Equal to the software value |
   | Speed | `2,664,124` and `2,664,212` squarings/s, 0.1% below `200 MHz / 75` |
   | Loading the tables (`2,580,480` words) | About `2.8 s` |
   | Power during a run (`Vccint` only) | `10 W`, highest reading `14 W` |

   The longest run took 101 seconds, so this says nothing about errors over days of running. See [`playbook_bitfile_creation_on_aws.md`](playbook_bitfile_creation_on_aws.md) for EC2 build/AFI creation and [`playbook_run_on_f2.md`](playbook_run_on_f2.md) for `f2.6xlarge` deployment.
