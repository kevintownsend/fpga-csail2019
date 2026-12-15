# Architecture Specification

> **Status:** Baseline v0.1 Architecture Specification — Core architectural choices are locked below. Exact BRAM chunk width $c$, internal pipeline stage depth, and the final folding factor $M \in \{4, 6\}$ will be finalized after golden-model proof and Vivado out-of-context (OOC) timing/utilization runs on `xcvu47p`.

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

### 2.3 Clocking & SLR Partitioning

- **Control Clock (`clk_main_a0`):** Standard 250 MHz AWS Shell clock drives the AXI-Lite OCL register bank and host-facing logic in `SLR1`.
- **Core Solver Clock (`clk_core`):** Generated via `AWS_CLK_GEN` using an HDK clock recipe (targeting **250–400 MHz** depending on $M$ and routing closure).
- **Clock Domain Crossing (CDC):** Because host reads/writes occur only while the solver is `IDLE` or `PAUSED` (or via a latched snapshot), CDC between `clk_main_a0` and `clk_core` is confined to synchronized control pulses, status flags, and static state/table buses.
- **SLR Boundary Discipline:** Any 3072-bit or partial-product bus crossing Super Long Line (SLL) boundaries between `SLR0`, `SLR1`, and `SLR2` must be explicitly registered immediately before and after the SLR crossing (`pblock` constraints in `aws/cl_csail2019/build/constraints/`).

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

Unlike Intel Agilex DSPs ($27 \times 27$), AMD `DSP48E2` slices provide a **$27 \times 18$ signed** multiplier (`A[26:0] * B[17:0]`). By zero-extending each 17-bit unsigned limb (`{1'b0, x_j}` on `B` and `{10'b0, x_i}` on `A`), every limb product $x_i \cdot x_j$ fits **1:1 inside a single `DSP48E2`** without multi-DSP tiling or signed/unsigned correction logic.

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

### 4.2 Overlapped Multi-Cycle Schedule (1-Cycle Offset Horner Reduction)

Because the squarer steps high-to-low across $M$ windows ($H_0, H_1, \dots, H_{M-1}$), modular reduction follows **Horner's rule** over $K_L$-limb windows using a **single shared reduction table bank** anchored at bit $N$. Reduction step $R_m$ executes 1 cycle behind squarer slice $S_m$ (concurrently with $S_{m+1}$):

```text
Cycle:    0      1      2     ...   M-1     M     M+1   ...
Squarer: [S_0]  [S_1]  [S_2]  ...  [S_{M-1}]  --    --  [next S_0]
Reducer:   --   [R_0]  [R_1]  ...  [R_{M-2}] [R_{M-1}] [Norm]
```

On reduction step $m$, the redundant accumulator $A[0 \dots L_{\text{base}}]$ is shifted left by $K_L$ limbs: its top $K_L + 1$ limbs $A_{\text{hi}}$ are summed with $H_m$ (plus any 2-limb lower-window spill folded in on $m = M-1$), normalized via a 1-limb local carry split into `reduce_limbs` ($K_L + 3$) 17-bit limbs $V'_m$, and reduced through the shared lookup tables into $A_{\text{lo}}$ (plus accumulated lower limbs $X_{\text{lo}}$ on $m = M-1$). A shallow column compressor tree and **1-limb local carry re-normalization** restore every limb to $\le 65{,}641 < 2^{17}$ without any global carry chain.

### 4.3 URAM/BRAM Table-Based Modular Reduction

Each $(w+1)$-bit limb $V'_m[u]$ ($u = 0 \dots K_L + 2$) is split into $c$-bit lookup chunks ($c = 9$ nominal: 9-bit `[8:0]` + 8-bit `[16:9]`). Each table $T_{u,p}$ stores the precomputed 3072-bit residue:

$$T_{u,p}[v] = \left(v \cdot 2^{N + u \cdot w + \text{off}_p}\right) \bmod n, \qquad v \in [0, 2^{\text{width}_p} - 1]$$

encoded in 16-bit canonical limb format. Using Horner's shared single-window table bank keeps total storage comfortably within `XCVU47P`'s **960 `URAM288` blocks (276.48 Mb)**:

| `FOLD_FACTOR` ($M$) | `reduce_limbs` ($K_L+3$) | Tables ($c=9$) | Total Entries | Table Storage | Packed `URAM288` Est. |
| --- | --- | --- | --- | --- | --- |
| `6` | 35 | 70 | 26,880 | 82.58 Mb (9.84 MiB) | ~301 / 960 (~31%) |
| `4` | 51 | 102 | 39,168 | 120.32 Mb (14.34 MiB) | ~430 / 960 (~45%) |

Two compile-time table modes are supported via `TABLE_ROM_MODE`:

- **`TABLE_ROM_MODE = 0` (Default — Runtime-Loadable Memory):** Implemented with Simple Dual-Port `URAM288`/`RAMB36E2` blocks. Port A is written over AXI-Lite while the core is `IDLE`; Port B is read-only during `RUN`. Allows testing small moduli, synthetic edge cases, and milestone restarts without rebuilding the AWS AFI.
- **`TABLE_ROM_MODE = 1` (Compile-Time ROM):** Initializes tables from `.mem` files generated by `model/gen_vectors.py --export-tables` for fixed CSAIL 2019 $n$, eliminating write-port routing for final production timing closure.

### 4.4 Core SystemVerilog Parameters

| Parameter | Nominal Default | Description |
| --- | --- | --- |
| `MOD_BITS` | `3072` | Modulus bit width $N$ |
| `LIMB_W` | `16` | Base radix bit width $w$ |
| `REDUNDANT_BITS` | `1` | Extra redundancy bits $r$ per limb (17-bit total limb) |
| `NUM_LIMBS` | `193` | $\lceil N / w \rceil + 1$ guard limb |
| `FOLD_FACTOR` | `6` | Multi-cycle folding factor $M \in \{4, 6\}$ |
| `TABLE_CHUNK_W` | `9` | Reduction lookup chunk width $c$ (512- + 256-entry tables per limb) |
| `TABLE_ROM_MODE` | `0` | `0`: runtime-loadable memory; `1`: compile-time initialized ROM |

---

## 5. AWS F2 Shell & Host Control Interface (`aws/cl_csail2019/`)

### 5.1 Shell Boundary & Tie-Offs

[`aws/cl_csail2019/design/cl_csail2019.sv`](../aws/cl_csail2019/design/cl_csail2019.sv) instantiates [`csail2019_ocl_top`](../aws/cl_csail2019/design/csail2019_ocl_top.sv) (which binds [`csail2019_ocl_regs`](../aws/cl_csail2019/design/csail2019_ocl_regs.sv) to [`csail2019_solver_core`](../rtl/core/csail2019_solver_core.sv)) and connects only:

- `ocl_cl_*` / `cl_ocl_*` (32-bit AXI4-Lite slave on BAR0, clocked by `clk_main_a0`)
- `clk_main_a0`, `rst_main_n` (synchronized via a 2-FF active-low bridge), `cl_sh_id0`/`cl_sh_id1`, and `cl_sh_status_vled` (and future `AWS_CLK_GEN` `clk_core`)

All unused interfaces (`FLR`, `DDR`, `SDA`, `SH_BAR1`, `DMA_PCIS`, `PCIM`, `APPPF_IRQ`) are tied to valid inactive defaults via AWS F2 HDK `unused_*_template.inc` includes.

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

## 6. Verification & Bring-Up Plan

1. **Golden Reference Model (`model/`):** Implement bit-exact redundant-limb squaring + table reduction in Python; prove the guard-limb non-overflow bound; generate vectors for scaled test moduli (e.g., 128/256-bit) and full 3072-bit CSAIL 2019 $n$.
2. **Unit & Core RTL Simulation (`rtl/` + `sim/`):** Verify individual `DSP48E2` limb multipliers, compressor trees, BRAM reduction tables, and multi-iteration solver loops against `model/` test vectors.
3. **Vivado OOC Synthesis & P&R Benchmark:** Synthesize `rtl/core/` out-of-context on `xcvu47p` for `FOLD_FACTOR = 4` and `FOLD_FACTOR = 6` to measure `DSP48E2`/LUT usage, SLR crossings, $F_{\max}$, and $T_{\text{sq}}$ before locking $M$.
4. **AWS F2 HDK CL Simulation (`aws/cl_csail2019/verif/`):** Simulate AXI-Lite OCL table loading, state initialization, pause/resume checkpointing, and `DONE` readout inside the AWS Small Shell testbench.
5. **DCP / AFI Build & EC2 F2 Bring-Up (`sw/`):** Generate `.dcp` with `aws_build_dcp_from_cl.py --mode small_shell`, create AFI, and run end-to-end milestone verification on an AWS `f2` instance.
