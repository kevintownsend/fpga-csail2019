# Architecture Specification

> **Status:** v1.0 Implemented Architecture — Core RTL, AWS F2 Small Shell wrapper, C11/Python runtime, and verification suites are implemented and verified locally. Locked 3072-bit production defaults in [`cl_csail2019_defines.vh`](../aws/cl_csail2019/design/cl_csail2019_defines.vh): `MOD_BITS=3072`, `FOLD_FACTOR=6`, `TABLE_CHUNK_W=9`, `READ_PHASES=3`, `TABLE_ROM_MODE=0`, **`CYC_PER_ITER=59`** (`3,121 DSP48E2`, `516 URAM288`). Full 3072-bit AWS F2 Small Shell timing closure on `XCVU47P` is actively in progress.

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

- **Single-Clock Operation (`clk_main_a0`):** The current build runs both the AXI4-Lite OCL register bank and the solver core directly on the AWS Small Shell's fixed **250 MHz `clk_main_a0`** clock (no `AWS_CLK_GEN` or CDC required at 250 MHz). A future speed-up build can optionally instantiate `AWS_CLK_GEN` with CDC bridges around `csail2019_ocl_regs` to tune `clk_core` independently.
- **Synchronous Reset Discipline:** A 2-FF `rst_main_n_sync` synchronizer in [`cl_csail2019.sv`](../aws/cl_csail2019/design/cl_csail2019.sv) (declared *before* `unused_ddr_template.inc`, which references it) drives `u_ocl_regs` and a kept synchronous reset fanout register (`rst_n_core_q`, `max_fanout = 128`) in [`csail2019_ocl_top.sv`](../aws/cl_csail2019/design/csail2019_ocl_top.sv). All core, wrapper, `DSP48E2`, and table-staging flip-flops use **synchronous resets** (`always_ff @(posedge clk)`) to avoid global async `CLR` recovery violations across SLRs and unlock `DSP48E2` `PREG = 1` packing.
- **3-SLR Spatial Bit-Slice Partitioning ([`small_shell_cl_pnr_user.xdc`](../aws/cl_csail2019/build/constraints/small_shell_cl_pnr_user.xdc)):** Because `774 URAM288` exceeds the capacity of two SLRs (`640` max), the design splits residue tables **vertically by 72-bit output bit slice** rather than by bank index — keeping all 36 URAM outputs for each column `j` inside the same SLR as its `col_compressor`:

  | Pblock | Clock Regions (Small Shell Legal Bounds) | `URAM288` Slices | Co-Located Modules & Replicated State (`3072b, M=6, p=2`) |
  | --- | --- | --- | --- |
  | `pblock_CL_SLR0` | Non-static CRs & partial-CR bounds in `SLR0` | `gen_slice[0..14]` (`270` / `320`) | `gen_col[0..67].u_col_sum`, cols `0..67` regs, `gen_tile[0..10]`, `state_slr0_q` |
  | `pblock_CL_SLR1` | Non-static CRs & partial-CR bounds in `SLR1` (`SNAPPING_MODE ON`) | `gen_slice[15..28]` (`252` / `320`) | `u_ocl_regs`, `gen_col[68..129].u_col_sum`, cols `68..129` regs, `gen_tile[11..20]`, `state_slr1_q` |
  | `pblock_CL_SLR2` | `CLOCKREGION_X0Y8:CLOCKREGION_X7Y11` | `gen_slice[29..42]` (`252` / `320`) | `gen_col[130..191].u_col_sum`, cols `130..191` regs, `gen_tile[21..31]`, `u_top_mul`, `state_slr2_q` |

  Constraints anchor **hierarchical module instances** (`u_col_sum`, `u_lo_sum`, `u_hi_sum`, `u_mul`, `u_ocl_regs`) rather than overlapping leaf-cell regexes, preventing Vivado from splitting merged `LUT → CARRY8` cones across SLR boundaries. Exact non-static CR and partial-CR bounds match AWS F2 HDK's `cl_dram_hbm_dma` Small Shell constraints to avoid `HDPR-23` overlap with static shell regions.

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

Following the **Gribok–Pasca–Langhammer (FPGA '23)** architecture adapted for `XCVU47P`, the solver pairs a **multi-cycle symmetric column-paired squarer** with **1-cycle-offset overlapped Horner table reduction**.

### 4.1 Folding Factor Trade-Off ($M \in \{4, 6\}$)

A full schoolbook square over $L = 193$ limbs requires:

$$P_{\text{total}} = \frac{L(L + 1)}{2} = \frac{193 \times 194}{2} = 18{,}721 \text{ distinct limb products}$$

where diagonal terms $x_i^2$ contribute weight $1$ and off-diagonal terms $x_i x_j$ ($i < j$) exploit squaring symmetry $2 x_i x_j$ via a wiring-only 1-bit left shift before accumulation.

To balance `DSP48E2` demand across all $M$ cycles, cycle $m \in \{0, \dots, M-1\}$ pairs a high-order window $H_m$ (columns $k \in [L_{\text{base}} + d_0, L_{\text{base}} + d_0 + K_L - 1]$, plus column $2 L_{\text{base}}$ on $m = 0$) with its complementary low-order window $L_m$ (columns $k \in [d_0, d_0 + K_L - 1]$), where $K_L = L_{\text{base}} / M$ and $d_0 = (M - 1 - m) K_L$ steps high-to-low:

| Configuration | `FOLD_FACTOR` ($M$) | Window $K_L$ | `DSP48E2` / Cycle | % of Small Shell DSPs (~7,940) | Expected Trade-Off |
| --- | --- | --- | --- | --- | --- |
| Unfolded (infeasible) | 1 | 192 | 18,721 | >235% | Exceeds `XCVU47P` capacity |
| Aggressive Folding | 4 | 48 | 4,680–4,681 | ~59% | Fewer cycles/iter; tighter SLR routing & lower $F_{\max}$ |
| Balanced Folding (FPGA '23 baseline) | 6 | 32 | 3,120–3,121 | ~39% | Comfortable routing headroom across 3 SLRs; higher $F_{\max}$ |

Both $M = 4$ and $M = 6$ are supported via the compile-time parameter `FOLD_FACTOR` so Vivado OOC synthesis determines which achieves lower $T_{\text{sq}} = N_{\text{cyc}} \cdot T_{\text{clk}}$.

### 4.2 4-Stage Pipelined Squarer, Per-SLR State Replication & Overlapped Horner Schedule

To prevent 3,281-bit operand broadcast across SLRs and keep combinational adder depths short at 250 MHz:

- **Per-SLR replicated operand banks ([`csail2019_solver_core.sv`](../rtl/core/csail2019_solver_core.sv)):** Instead of a single global `state_q`, the solver maintains three identical banks (`state_slr0_q`, `state_slr1_q`, `state_slr2_q`, marked `equivalent_register_removal = "no"`) updated in lockstep on `iter_complete` and `state_wr_en`. Each squarer tile reads strictly from its local SLR copy (`limbs_in_slr0/1/2`); host readback reads `state_slr1_q` locally in `SLR1`.
- **4-stage pipelined squarer ([`squarer_slice.sv`](../rtl/core/squarer_slice.sv)):** Each tile keeps local `slice_m_tile_q`, `en_s1_tile_q`, and `en_s2_tile_q` control registers (mirrored for `u_top_mul` in `SLR2`), eliminating high-fanout cross-SLR control nets into `DSP48E2` slices:
  1. **Stage 0 (`en_s1_pre`):** Local `slice_m_tile_q` → static $M$-to-1 operand muxes from local SLR state copy → `AREG/BREG` input registers inside [`limb_mul_dsp48.sv`](../rtl/primitives/limb_mul_dsp48.sv) (plus `is_lo_s0_q`/`is_hi_s0_q`).
  2. **Stage 1 (`en_s1_tile_q`):** `DSP48E2` multiply → `PREG` output register (plus `is_lo_s1_q`/`is_hi_s1_q`).
  3. **Stage 2 (`en_s2_tile_q`):** Stage 1 of pipelined [`col_compressor.sv`](../rtl/primitives/col_compressor.sv) (`PIPELINED = 1, NUM_GROUPS = 8`) registers 8 partial group sums per `u_lo_sum`/`u_hi_sum` tree (plus `d0_s2_q` and `top_prod_s2_q`).
  4. **Stage 3 (`en_s3`):** Final 8-input sum → 3-digit `(a, b, d)` split → local neighbor sum (`lo_next`/`hi_next`) → registered `hi_limbs_q`/`lo_limbs_q`.
- **Multi-phase Horner reducer ([`horner_reducer.sv`](../rtl/core/horner_reducer.sv)):** On reduction step $m$, the redundant accumulator `acc_q` shifts left by $K_L$ limbs: its top $K_L + 1$ limbs $A_{\text{hi}}$ sum with $H_m$ (plus any 2-limb lower-window spill on $m = M-1$), pass through a 1-limb local carry split into `reduce_limbs` ($K_L + 3$) 17-bit limbs `vp_m`, and index the shared True Dual-Port `URAM288` bank over `READ_PHASES` cycles:
  `rd_en` → `oreg_en` → `sum_s1_en` (Stage 1 of pipelined `u_col_sum`, `NUM_GROUPS = 4`) → `acc_sum_en` (Stage 2 + `partial_col_q` accumulation) → `acc_norm_en` (1-limb local carry normalization restoring every limb to $\le 65{,}609 < 2^{17}$).

Because the squarer steps high-to-low across $M$ windows ($H_0, \dots, H_{M-1}$), the 4-stage squarer for slice $m+1$ loads `slice_m_tile_q` at `sub = 0` and overlaps cleanly inside slice $m$'s Horner phase at `sub = READ_PHASES, +1, +2, +3` with zero extra per-slice bubbles:

```text
Setup (4 cyc):  PH_S0_0 [S0.0] -> PH_S0_1 [S0.1] -> PH_S0_2 [S0.2] -> PH_S0_3 [S0.3]
Each slice m (READ_PHASES + 4 cycles, e.g. 6 cycles for READ_PHASES = 2):
  sub=0: [rd ph0] [x_lo] [load slice_m_tile_q]
  sub=1: [rd ph1] [oreg ph0]
  sub=2:          [oreg ph1] [sum_s1 ph0] [S_{m+1}.0 (en_s1_pre)]
  sub=3:                     [sum_s1 ph1] [acc_sum ph0] [S_{m+1}.1 (en_s1_tile_q)]
  sub=4:                                  [acc_sum ph1] [S_{m+1}.2 (en_s2_tile_q)]
  sub=5:                                                [acc_norm]  [S_{m+1}.3 (en_s3)]
```

Total loop latency per sequential squaring:

$$N_{\text{cyc}} = M \cdot (\text{READ\_PHASES} + 6) + 5$$

For the locked 3072-bit default (`M = 6`, `READ_PHASES = 3`), **`CYC_PER_ITER = 59` cycles/squaring** (`~4.24M sq/s` at 250 MHz). Both `state_mid_q → state_slr{0,1,2}_q` (`PH_STATE_DIST`) and `vp_m → vp_m_slr1_q → vp_m_slr{0,1_d,2}_q` (`vp_prep`/`vp_dist`) route strictly via `SLR1` hubs so every `URAM288` address and operand register update spans at most one SLR boundary with zero cross-SLR combinational control nets.

### 4.3 True Dual-Port `URAM288` Table-Based Modular Reduction

Each $(w+1)$-bit limb $V'_m[u]$ ($u = 0 \dots K_L + 2$) is split into $c$-bit lookup chunks ($c = 9$ nominal: 9-bit `[8:0]` + 8-bit `[16:9]`). Each table $T_{u,p}$ stores the precomputed 3072-bit residue:

$$T_{u,p}[v] = \left(v \cdot 2^{N + u \cdot w + \text{off}_p}\right) \bmod n, \qquad v \in [0, 2^{\text{width}_p} - 1]$$

encoded in 16-bit canonical limb format. [`reduction_table_bank.sv`](../rtl/primitives/reduction_table_bank.sv) packs **`SLOTS_PER_BANK = 2 * READ_PHASES`** tables into each single-clock **True Dual-Port (`tdp_ram_slice.sv`)** bank with 2-cycle synchronous read latency (`OREG_A/B` hard output registers), slicing each 3072-bit entry across **`43` × 72-bit `URAM288`** primitives:

| `FOLD_FACTOR` ($M$) | `reduce_limbs` ($K_L+3$) | Tables ($c=9$) | `READ_PHASES` | TDP Banks | `URAM288` (`banks × 43`) | % of `XCVU47P` (`960`) |
| --- | --- | --- | --- | --- | --- | --- |
| **`6` (default)** | `35` | `70` | **`3`** | **`12`** | **`516`** (`180 / 168 / 168`) | **`53.8%`** (3 SLRs) |
| `6` | `35` | `70` | `2` | `18` | `774` (`270 / 252 / 252`) | `80.6%` (3 SLRs) |
| `4` | `51` | `102` | `2` | `26` | `1,118` | `116.5%` (exceeds device) |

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
| `READ_PHASES` | `1` | `3` | Multi-phase TDP reads per Horner step (`6` tables/bank at `p=3`) |
| `TABLE_ROM_MODE` | `0` | `0` | `0`: runtime-loadable memory; `1`: compile-time initialized ROM |
| `CYC_PER_ITER` | derived | `59` | `FOLD_FACTOR * (READ_PHASES + 6) + 5` cycles per squaring |

---

## 5. AWS F2 Shell & Host Control Interface (`aws/cl_csail2019/`)

### 5.1 Shell Boundary & Tie-Offs

[`aws/cl_csail2019/design/cl_csail2019.sv`](../aws/cl_csail2019/design/cl_csail2019.sv) instantiates [`csail2019_ocl_top`](../aws/cl_csail2019/design/csail2019_ocl_top.sv) (which binds [`csail2019_ocl_regs`](../aws/cl_csail2019/design/csail2019_ocl_regs.sv) to [`csail2019_solver_core`](../rtl/core/csail2019_solver_core.sv)) and connects only:

- `ocl_cl_*` / `cl_ocl_*` (32-bit AXI4-Lite slave on BAR0, clocked by `clk_main_a0`)
- `clk_main_a0`, `rst_main_n` (synchronized via a 2-FF active-low bridge declared before `unused_ddr_template.inc`), `cl_sh_id0`/`cl_sh_id1` (`0xF019_1D0F` / `0x1D51_FEDC`), and `cl_sh_status_vled` (and optional future `AWS_CLK_GEN` `clk_core`).

Unused interfaces (`FLR`, `DDR`, `SDA`, `DMA_PCIS`, `PCIM`, `APPPF_IRQ`) are tied to valid inactive defaults via AWS F2 HDK `unused_*_template.inc` includes (`unused_sh_bar1_template.inc` does not exist on F2; remaining `cl_ports.vh` outputs including `cl_sh_status0/1/2`, extra `cl_sh_pcim_*`, virtual JTAG `tdo`, HBM APB monitors, and direct PCIe EP/RP outputs are tied off explicitly in `cl_csail2019.sv`). Inside [`csail2019_ocl_regs.sv`](../aws/cl_csail2019/design/csail2019_ocl_regs.sv), `core_start`, `core_resume`, and `core_soft_reset` are **registered 1-cycle pulses** so control status bits such as `tables_loaded_q` never drive combinational datapath cones across SLRs.

### 5.2 OCL AXI-Lite Register Map (BAR0)

All registers are 32-bit word-aligned (`addr[11:2]`). Multi-word 64-bit counters latch atomically when reading `_LO` (capturing `CURR_ITER_HI` into a shadow register) or when the solver is `PAUSED`/`IDLE`/`DONE`.

| Byte Offset | Name | Access | Description |
| --- | --- | --- | --- |
| `0x0000` | `CTRL` | RW | `[0]` `START` (W1P, gated by `TABLES_LOADED \|\| ROM_MODE`), `[1]` `PAUSE_REQ` (RW sticky level; auto-cleared on `START`/`RESUME`/`SOFT_RESET`), `[2]` `RESUME` (W1P), `[3]` `SOFT_RESET` (W1P) |
| `0x0004` | `STATUS` | RO | `[1:0]` `STATE` (`0=IDLE`, `1=RUN`, `2=PAUSED`, `3=DONE`), `[2]` `TABLES_LOADED` (preserved across `SOFT_RESET`), `[3]` `ROM_MODE`, `[4]` `PAUSE_REQ` |
| `0x0008` | `BUILD_ID` | RO | `{8'hC5, 4'h1, FOLD_FACTOR[3:0], NUM_LIMBS[7:0], READ_PHASES[3:0], TABLE_CHUNK_W[3:0]}` |
| `0x000C` | `CLK_CFG` | RO | `{MOD_BITS[11:0], CYC_PER_ITER[7:0], LIMB_W[4:0], REDUNDANT_BITS[2:0], CLK_CFG_ID[3:0]}` |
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
| `0x0400`–`0x07FC` | `STATE_LIMB[0..NUM_LIMBS-1]` | RW | `NUM_LIMBS` words (`[LIMB_BITS-1:0]`; `0x0400`–`0x0700` for 193 limbs); RW in `IDLE`, RO in `PAUSED`/`DONE` |

### 5.3 Host Checkpointing Flow (`sw/`)

1. Host loads precomputed reduction tables via `TABLE_*` (if `TABLE_ROM_MODE = 0`), writes initial $W(0)$ limbs into `STATE_LIMB[0..192]`, configures `TARGET_ITER` and `CHKPT_INT`, and pulses `CTRL.START`.
2. Either via `CHKPT_INT` auto-pause or host-initiated `CTRL.PAUSE_REQ`, the solver halts cleanly on an iteration boundary (`STATUS.STATE == PAUSED`).
3. Host reads `CURR_ITER_LO/HI` and `STATE_LIMB[0..192]`, reconstructs $W(i) = \sum x_j 2^{16j} \bmod n$, persists the checkpoint to disk, and optionally spot-checks recent steps in software before pulsing `CTRL.RESUME`.

---

## 6. Verification & Bring-Up Status

1. **Golden Reference Model (`model/`):** **Done** (`6/6` `unittest` pass) — bit-exact redundant-limb squaring + Horner reduction, analytical non-overflow closure proof, and vector/table export.
2. **Core & OCL RTL Simulation (`rtl/`, `sim/`, `aws/cl_csail2019/verif/`):** **Done** — Verilator 5.032 and Vivado 2026.2 `xsim` pass (`0` errors, `0` warnings) across `tiny128`/`small256`, `TABLE_ROM_MODE = 0/1`, `READ_PHASES = 1/2`, and `cl_csail2019.sv` lint.
3. **Host Runtime Software (`sw/` + `aws/cl_csail2019/software/runtime/`):** **Done** — C11 BAR0 runtime library (`MOCK=1` passes with `-Wall -Wextra -Werror`) and stdlib-only Python orchestrator (`11/11` `unittest` pass including `ctypes` FFI test).
4. **Local Vivado OOC Synthesis & P&R (`xcvu47p-fsvh2892-2-e`):** **Done** — `small256` with F2 constraints closes 250 MHz cleanly after pipelining (`WNS = +0.320 ns` / `271.7 MHz`, up from `-0.537 ns` / `220.4 MHz`; `WHS = +0.039 ns`, `0` critical warnings, `0` latches).
5. **AWS F2 Small Shell 3072-bit DCP / AFI Build & Bring-Up:** **In Progress** — live HDK wrapper, encryption/synth scripts, and legal Small Shell CR floorplan aligned with `aws-fpga` (`f2`). See [`playbook_bitfile_creation_on_aws.md`](playbook_bitfile_creation_on_aws.md) for EC2 build/AFI creation and [`playbook_run_on_f2.md`](playbook_run_on_f2.md) for `f2.6xlarge` deployment.
