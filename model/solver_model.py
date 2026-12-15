"""Bit-exact redundant-limb multi-cycle modular squarer and Horner table reducer."""

from __future__ import annotations

from dataclasses import dataclass
import json
import math
from pathlib import Path
from typing import Iterator, Sequence

from .params import SolverConfig


@dataclass(frozen=True)
class TableStats:
    """Memory footprint summary for the shared Horner reduction table bank."""

    num_tables: int
    total_entries: int
    entry_bits: int
    total_bits: int
    megabits: float
    mib: float
    uram288_4k_banks: int
    bram36_512_banks: int


@dataclass(frozen=True)
class SquarerSliceResult:
    """Output of a single squarer cycle m in {0, ..., fold_factor - 1}."""

    cycle: int
    d0: int
    hi_limbs: tuple[int, ...]
    lo_limbs: tuple[int, ...]
    dsp_count: int


@dataclass(frozen=True)
class BoundProof:
    """Worst-case analytical bit-width and non-overflow closure proof."""

    max_input_limb: int
    max_col_sum: int
    max_d_digit: int
    max_s_limb: int
    max_v_limb: int
    max_vp_limb: int
    max_v_top_carry: int
    max_acc_col_sum: int
    max_carry_out: int
    max_out_limb: int
    max_guard_limb: int
    dsp_counts_per_cycle: tuple[int, ...]
    total_dsp_products: int
    expected_dsp_products: int
    closed: bool


class ReductionTables:
    """Precomputed modular reduction lookup tables for a single Horner window."""

    def __init__(self, cfg: SolverConfig, modulus: int) -> None:
        if modulus < 2 or modulus >= (1 << cfg.mod_bits):
            raise ValueError(
                f"modulus must satisfy 2 <= n < 2^{cfg.mod_bits} (got bit_length={modulus.bit_length()})"
            )
        self.cfg = cfg
        self.modulus = modulus
        self.chunk_specs = cfg.chunk_specs
        # tables[u][p][v] -> tuple of cfg.base_limbs canonical w-bit limbs
        self.tables: list[list[list[tuple[int, ...]]]] = []
        mask = cfg.base_mask
        w = cfg.limb_w

        for u in range(cfg.reduce_limbs):
            limb_tables: list[list[tuple[int, ...]]] = []
            for offset, width in self.chunk_specs:
                shift = cfg.mod_bits + u * w + offset
                base_mod = (1 << shift) % modulus
                entries: list[tuple[int, ...]] = []
                # Incremental addition mod n avoids large shift-multiply per entry.
                acc = 0
                for v in range(1 << width):
                    if v == 0:
                        entries.append((0,) * cfg.base_limbs)
                    else:
                        acc += base_mod
                        if acc >= modulus:
                            acc -= modulus
                        entries.append(
                            tuple((acc >> (j * w)) & mask for j in range(cfg.base_limbs))
                        )
                limb_tables.append(entries)
            self.tables.append(limb_tables)

    def stats(self) -> TableStats:
        num_tables = self.cfg.reduce_limbs * len(self.chunk_specs)
        entries_per_limb = sum(1 << width for _, width in self.chunk_specs)
        total_entries = self.cfg.reduce_limbs * entries_per_limb
        entry_bits = self.cfg.mod_bits
        total_bits = total_entries * entry_bits
        uram_slices_wide = math.ceil(entry_bits / 72)
        uram288_4k_banks = math.ceil(total_entries / 4096) * uram_slices_wide
        bram36_512_banks = math.ceil(total_entries / 512) * uram_slices_wide
        return TableStats(
            num_tables=num_tables,
            total_entries=total_entries,
            entry_bits=entry_bits,
            total_bits=total_bits,
            megabits=total_bits / 1_000_000.0,
            mib=total_bits / (8 * 1024 * 1024),
            uram288_4k_banks=uram288_4k_banks,
            bram36_512_banks=bram36_512_banks,
        )

    def export_mem(self, out_dir: str | Path) -> list[Path]:
        """Write one $readmemh-compatible .mem file per (u, p) lookup table."""
        dest = Path(out_dir)
        dest.mkdir(parents=True, exist_ok=True)
        hex_digits = (self.cfg.mod_bits + 3) // 4
        w = self.cfg.limb_w
        written: list[Path] = []
        manifest_tables: list[dict[str, int | str]] = []

        table_sel = 0
        for u, limb_tables in enumerate(self.tables):
            for p, ((offset, width), entries) in enumerate(zip(self.chunk_specs, limb_tables)):
                fname = f"table_u{u:03d}_p{p}.mem"
                fpath = dest / fname
                lines = []
                for entry in entries:
                    val = sum(limb << (j * w) for j, limb in enumerate(entry))
                    lines.append(f"{val:0{hex_digits}x}")
                fpath.write_text("\n".join(lines) + "\n", encoding="utf-8")
                written.append(fpath)
                manifest_tables.append(
                    {
                        "table_sel": table_sel,
                        "limb_u": u,
                        "chunk_p": p,
                        "bit_offset": offset,
                        "bit_width": width,
                        "depth": len(entries),
                        "file": fname,
                    }
                )
                table_sel += 1

        manifest_path = dest / "tables_manifest.json"
        manifest_path.write_text(
            json.dumps(
                {
                    "preset": self.cfg.name,
                    "mod_bits": self.cfg.mod_bits,
                    "limb_w": self.cfg.limb_w,
                    "reduce_limbs": self.cfg.reduce_limbs,
                    "tables": manifest_tables,
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )
        written.append(manifest_path)
        return written

    def iter_axi_writes(self) -> Iterator[tuple[int, int, int, int]]:
        """Yield (table_sel, addr, word_idx, wdata_32b) matching BAR0 TABLE_* registers."""
        w = self.cfg.limb_w
        words_per_entry = math.ceil(self.cfg.mod_bits / 32)
        table_sel = 0
        for limb_tables in self.tables:
            for entries in limb_tables:
                for addr, entry in enumerate(entries):
                    val = sum(limb << (j * w) for j, limb in enumerate(entry))
                    for word_idx in range(words_per_entry):
                        wdata = (val >> (32 * word_idx)) & 0xFFFF_FFFF
                        yield (table_sel, addr, word_idx, wdata)
                table_sel += 1


class RedundantSquarerModel:
    """Bit-exact golden model of the multi-cycle redundant-limb modular squarer."""

    def __init__(self, cfg: SolverConfig, modulus: int) -> None:
        self.cfg = cfg
        self.modulus = modulus
        self.tables = ReductionTables(cfg, modulus)

    def int_to_limbs(self, value: int) -> list[int]:
        """Encode a non-negative integer (< 2^(num_limbs * limb_w)) into redundant limbs."""
        if value < 0:
            raise ValueError("value must be non-negative")
        max_val = 1 << (self.cfg.num_limbs * self.cfg.limb_w)
        if value >= max_val:
            raise ValueError(f"value exceeds {self.cfg.num_limbs * self.cfg.limb_w} base bits")
        w = self.cfg.limb_w
        mask = self.cfg.base_mask
        return [(value >> (j * w)) & mask for j in range(self.cfg.num_limbs)]

    def limbs_to_int(self, limbs: Sequence[int]) -> int:
        """Evaluate redundant limbs to an exact Python integer."""
        if len(limbs) != self.cfg.num_limbs:
            raise ValueError(f"expected {self.cfg.num_limbs} limbs, got {len(limbs)}")
        w = self.cfg.limb_w
        total = 0
        for j, limb in enumerate(limbs):
            if limb < 0 or limb > self.cfg.limb_max:
                raise ValueError(f"limb[{j}]={limb} out of [0, {self.cfg.limb_max}]")
            total += limb << (j * w)
        return total

    def canonicalize(self, limbs: Sequence[int]) -> int:
        """Collapse redundant limbs and perform final canonical reduction mod n."""
        return self.limbs_to_int(limbs) % self.modulus

    def _column_product_and_dsps(self, limbs: Sequence[int], k: int) -> tuple[int, int]:
        """Compute P_k = sum_{i+j=k} x_i * x_j using symmetry, returning (P_k, dsp_count)."""
        n_limbs = self.cfg.num_limbs
        i_min = max(0, k - (n_limbs - 1))
        i_max = k // 2
        total = 0
        dsps = 0
        for i in range(i_min, i_max + 1):
            j = k - i
            prod = limbs[i] * limbs[j]
            if i == j:
                total += prod
            else:
                total += prod << 1
            dsps += 1
        return total, dsps

    def slice_pair_indices(self, m: int) -> list[tuple[int, int]]:
        """Return all (i, j) pairs (0 <= i <= j < num_limbs) evaluated on cycle m."""
        if m < 0 or m >= self.cfg.fold_factor:
            raise ValueError(f"cycle m={m} out of range [0, {self.cfg.fold_factor - 1}]")
        n_limbs = self.cfg.num_limbs
        l_base = self.cfg.base_limbs
        k_l = self.cfg.window_limbs
        d0 = (self.cfg.fold_factor - 1 - m) * k_l

        cols: list[int] = []
        for u in range(k_l):
            cols.append(d0 + u)
            cols.append(l_base + d0 + u)
        if m == 0:
            cols.append(2 * l_base)

        pairs: list[tuple[int, int]] = []
        for k in cols:
            i_min = max(0, k - (n_limbs - 1))
            i_max = k // 2
            for i in range(i_min, i_max + 1):
                pairs.append((i, k - i))
        return pairs

    def square_slice(self, limbs: Sequence[int], m: int) -> SquarerSliceResult:
        """Execute squarer slice m (0 = MSB window ... M-1 = LSB window)."""
        if len(limbs) != self.cfg.num_limbs:
            raise ValueError(f"expected {self.cfg.num_limbs} limbs, got {len(limbs)}")
        for j, x in enumerate(limbs):
            if x < 0 or x > self.cfg.limb_max:
                raise ValueError(f"input limb[{j}]={x} exceeds [0, {self.cfg.limb_max}]")
        if m < 0 or m >= self.cfg.fold_factor:
            raise ValueError(f"cycle m={m} out of range [0, {self.cfg.fold_factor - 1}]")

        w = self.cfg.limb_w
        mask = self.cfg.base_mask
        l_base = self.cfg.base_limbs
        k_l = self.cfg.window_limbs
        d0 = (self.cfg.fold_factor - 1 - m) * k_l

        dsp_count = 0

        # Upper window: k in [l_base + d0, l_base + d0 + k_l - 1], plus 2*l_base on m==0.
        hi_cols = k_l + (1 if m == 0 else 0)
        hi_limbs = [0] * self.cfg.reduce_limbs
        for u in range(hi_cols):
            p_k, dsps = self._column_product_and_dsps(limbs, l_base + d0 + u)
            dsp_count += dsps
            a_k = p_k & mask
            b_k = (p_k >> w) & mask
            d_k = p_k >> (2 * w)
            assert d_k <= mask, f"d_k={d_k} exceeded limb_w={w}"
            hi_limbs[u] += a_k
            hi_limbs[u + 1] += b_k
            hi_limbs[u + 2] += d_k

        # Lower window: k in [d0, d0 + k_l - 1].
        lo_limbs = [0] * (k_l + 2)
        for u in range(k_l):
            p_k, dsps = self._column_product_and_dsps(limbs, d0 + u)
            dsp_count += dsps
            a_k = p_k & mask
            b_k = (p_k >> w) & mask
            d_k = p_k >> (2 * w)
            assert d_k <= mask, f"d_k={d_k} exceeded limb_w={w}"
            lo_limbs[u] += a_k
            lo_limbs[u + 1] += b_k
            lo_limbs[u + 2] += d_k

        return SquarerSliceResult(
            cycle=m,
            d0=d0,
            hi_limbs=tuple(hi_limbs),
            lo_limbs=tuple(lo_limbs),
            dsp_count=dsp_count,
        )

    def reduce_step(
        self,
        acc: Sequence[int],
        h_limbs: Sequence[int],
        m: int,
        lo_limbs_final: Sequence[int] | None = None,
        lo_spill: Sequence[int] | None = None,
    ) -> tuple[list[int], dict[str, list[int]]]:
        """Execute one Horner window modular reduction step (1-cycle offset behind squarer)."""
        l_base = self.cfg.base_limbs
        k_l = self.cfg.window_limbs
        w = self.cfg.limb_w
        mask = self.cfg.base_mask
        m_last = self.cfg.fold_factor - 1

        if len(acc) != self.cfg.num_limbs:
            raise ValueError(f"expected acc length {self.cfg.num_limbs}, got {len(acc)}")
        if len(h_limbs) != self.cfg.reduce_limbs:
            raise ValueError(f"expected h_limbs length {self.cfg.reduce_limbs}, got {len(h_limbs)}")

        # 1. Shift acc left by K_L limbs: split into A_lo[0..L_base-1] and A_hi[0..K_L].
        a_lo = [0] * k_l + list(acc[: l_base - k_l])
        a_hi = list(acc[l_base - k_l :])  # length k_l + 1

        # 2. Form V_m = A_hi + H_m (+ L_0 spill on the final Horner step).
        v_m = [0] * self.cfg.reduce_limbs
        for u in range(self.cfg.reduce_limbs):
            val = h_limbs[u]
            if u < len(a_hi):
                val += a_hi[u]
            if m == m_last and lo_spill is not None and u < len(lo_spill):
                val += lo_spill[u]
            v_m[u] = val

        # 3. 1-limb local carry split V_m -> V'_m (fits in w + 1 = limb_bits bits).
        vp_m = [0] * self.cfg.reduce_limbs
        carry = 0
        for u in range(self.cfg.reduce_limbs):
            vp_val = (v_m[u] & mask) + carry
            if vp_val > self.cfg.limb_max:
                raise AssertionError(
                    f"V'_m[{u}]={vp_val} exceeded limb_max={self.cfg.limb_max} at step m={m}"
                )
            vp_m[u] = vp_val
            carry = v_m[u] >> w
        if carry != 0:
            raise AssertionError(f"Unhandled top carry={carry} out of V_m at step m={m}")

        # 4. Lookup precomputed residues and sum columns across 0..L_base-1.
        col = list(a_lo)
        if m == m_last and lo_limbs_final is not None:
            if len(lo_limbs_final) != l_base:
                raise ValueError(f"expected lo_limbs_final length {l_base}")
            for j in range(l_base):
                col[j] += lo_limbs_final[j]

        chunk_specs = self.tables.chunk_specs
        raw_tables = self.tables.tables
        for u, vp_u in enumerate(vp_m):
            for p, (offset, width) in enumerate(chunk_specs):
                chunk_val = (vp_u >> offset) & ((1 << width) - 1)
                if chunk_val == 0:
                    continue
                entry = raw_tables[u][p][chunk_val]
                for j in range(l_base):
                    col[j] += entry[j]

        # 5. 1-limb local carry re-normalization -> next redundant accumulator.
        next_acc = [0] * self.cfg.num_limbs
        carry = 0
        for j in range(l_base):
            out_val = (col[j] & mask) + carry
            if out_val > self.cfg.limb_max:
                raise AssertionError(
                    f"next_acc[{j}]={out_val} exceeded limb_max={self.cfg.limb_max} at step m={m}"
                )
            next_acc[j] = out_val
            carry = col[j] >> w
        if carry > self.cfg.limb_max:
            raise AssertionError(
                f"guard limb={carry} exceeded limb_max={self.cfg.limb_max} at step m={m}"
            )
        next_acc[l_base] = carry

        return next_acc, {"v_m": v_m, "vp_m": vp_m, "col_sum": col}

    def square_mod(
        self, limbs: Sequence[int], return_trace: bool = False
    ) -> list[int] | tuple[list[int], dict[str, object]]:
        """Execute one complete modular squaring iteration in redundant representation."""
        l_base = self.cfg.base_limbs
        acc = [0] * self.cfg.num_limbs
        x_lo = [0] * l_base
        lo_spill = [0, 0]

        slice_traces: list[dict[str, object]] = []
        reduce_traces: list[dict[str, object]] = []

        # Pipeline view: squarer runs m=0..M-1; reducer runs 1 cycle behind (m=0..M-1).
        pending_h: tuple[int, ...] | None = None
        for cyc in range(self.cfg.fold_factor + 1):
            if cyc < self.cfg.fold_factor:
                s_res = self.square_slice(limbs, cyc)
                for u, val in enumerate(s_res.lo_limbs):
                    pos = s_res.d0 + u
                    if pos < l_base:
                        x_lo[pos] += val
                    else:
                        spill_idx = pos - l_base
                        if spill_idx >= len(lo_spill):
                            raise AssertionError(f"unexpected lower spill index {spill_idx}")
                        lo_spill[spill_idx] += val
                if return_trace:
                    slice_traces.append(
                        {
                            "cycle": cyc,
                            "d0": s_res.d0,
                            "hi_limbs": list(s_res.hi_limbs),
                            "lo_limbs": list(s_res.lo_limbs),
                            "dsp_count": s_res.dsp_count,
                        }
                    )
                cur_h = s_res.hi_limbs
            else:
                cur_h = None

            if cyc >= 1:
                red_m = cyc - 1
                assert pending_h is not None
                is_last = red_m == self.cfg.fold_factor - 1
                acc, r_dbg = self.reduce_step(
                    acc=acc,
                    h_limbs=pending_h,
                    m=red_m,
                    lo_limbs_final=x_lo if is_last else None,
                    lo_spill=lo_spill if is_last else None,
                )
                if return_trace:
                    reduce_traces.append(
                        {
                            "step": red_m,
                            "v_m": r_dbg["v_m"],
                            "vp_m": r_dbg["vp_m"],
                            "acc_out": list(acc),
                        }
                    )

            pending_h = cur_h

        if return_trace:
            return acc, {
                "x_lo": x_lo,
                "lo_spill": lo_spill,
                "slices": slice_traces,
                "reduces": reduce_traces,
            }
        return acc

    def prove_bounds(self) -> BoundProof:
        """Compute exact worst-case bounds and verify non-overflow closure."""
        w = self.cfg.limb_w
        mask = self.cfg.base_mask
        max_in = self.cfg.limb_max

        # Worst-case single column sum across k = L_base (num_limbs ordered terms).
        max_col_sum = self.cfg.num_limbs * (max_in * max_in)
        max_d_digit = max_col_sum >> (2 * w)
        if max_d_digit > mask:
            raise AssertionError(f"max_d_digit={max_d_digit} > base_mask={mask}")

        # Any limb u <= K_L in H_m (+ spill at m = M-1) or X_lo receives at most a + b + d.
        max_s_limb = 2 * mask + max_d_digit
        max_s_top1 = mask + max_d_digit
        max_s_top2 = (max_in * max_in) >> (2 * w)

        # V_m[u] = A_hi[u] + H_m[u] (+ spill); A_hi is present only for u <= K_L.
        max_v_u = max_in + max_s_limb
        max_v_top1 = max_s_top1
        max_v_top2 = max_s_top2
        max_v_limb = max(max_v_u, max_v_top1, max_v_top2)

        max_v_carry = max_v_u >> w
        max_v_top1_carry = max_v_top1 >> w
        max_v_top_carry = max_v_top2 >> w

        max_vp_limb = max(
            mask + max_v_carry,
            (max_v_top2 & mask) + max_v_top1_carry,
        )

        # Column sum inside reduce_step (worst case on final step m = M-1 with A_lo and X_lo).
        num_tables = self.cfg.reduce_limbs * len(self.cfg.chunk_specs)
        max_acc_col_sum = num_tables * mask + max_in + max_s_limb
        max_carry_out = max_acc_col_sum >> w
        max_out_limb = mask + max_carry_out
        max_guard_limb = max_carry_out

        # Exact DSP count and pair coverage audit across all M slices.
        seen_pairs: set[tuple[int, int]] = set()
        dsp_counts: list[int] = []
        for m in range(self.cfg.fold_factor):
            pairs = self.slice_pair_indices(m)
            dsp_counts.append(len(pairs))
            for pair in pairs:
                if pair in seen_pairs:
                    raise AssertionError(f"Duplicate pair {pair} in slice {m}")
                seen_pairs.add(pair)

        expected_pairs = self.cfg.num_limbs * (self.cfg.num_limbs + 1) // 2
        closed = (
            max_d_digit <= mask
            and max_v_top_carry == 0
            and max_vp_limb <= max_in
            and max_out_limb <= max_in
            and max_guard_limb <= max_in
            and len(seen_pairs) == expected_pairs
        )

        return BoundProof(
            max_input_limb=max_in,
            max_col_sum=max_col_sum,
            max_d_digit=max_d_digit,
            max_s_limb=max_s_limb,
            max_v_limb=max_v_limb,
            max_vp_limb=max_vp_limb,
            max_v_top_carry=max_v_top_carry,
            max_acc_col_sum=max_acc_col_sum,
            max_carry_out=max_carry_out,
            max_out_limb=max_out_limb,
            max_guard_limb=max_guard_limb,
            dsp_counts_per_cycle=tuple(dsp_counts),
            total_dsp_products=sum(dsp_counts),
            expected_dsp_products=expected_pairs,
            closed=closed,
        )
