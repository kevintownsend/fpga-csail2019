"""CLI for analytical bound proofs, DSP/URAM sizing, and test vector generation."""

from __future__ import annotations

import argparse
from dataclasses import replace
import json
from pathlib import Path

from .params import PRESETS, SolverConfig, get_default_modulus, load_modulus_from_file
from .solver_model import RedundantSquarerModel


def _format_limbs_hex(limbs: list[int], limb_bits: int) -> str:
    hex_w = (limb_bits + 3) // 4
    return " ".join(f"{x:0{hex_w}x}" for x in limbs)


def _print_analysis(model: RedundantSquarerModel, is_synthetic: bool) -> None:
    cfg = model.cfg
    proof = model.prove_bounds()
    t_stats = model.tables.stats()
    mod_tag = "synthetic test modulus" if is_synthetic else "user-provided modulus"

    print(f"=== Preset: {cfg.name} ({mod_tag}, N={cfg.mod_bits} bits) ===")
    print(
        f"Limbs: base={cfg.base_limbs} x {cfg.limb_w}b + 1 guard = {cfg.num_limbs} "
        f"(redundant {cfg.limb_bits}b, max={cfg.limb_max})"
    )
    print(
        f"Folding: M={cfg.fold_factor}, window K_L={cfg.window_limbs} cols, "
        f"reduce_limbs={cfg.reduce_limbs}, chunks={cfg.chunk_specs}"
    )
    print(
        f"DSP48E2/cycle: {proof.dsp_counts_per_cycle} "
        f"(total={proof.total_dsp_products}, expected={proof.expected_dsp_products})"
    )
    print(
        f"Reduction tables: {t_stats.num_tables} tables, {t_stats.total_entries} entries, "
        f"{t_stats.megabits:.2f} Mb ({t_stats.mib:.2f} MiB), "
        f"~{t_stats.uram288_4k_banks} URAM288 / ~{t_stats.bram36_512_banks} RAMB36E2"
    )
    print(
        "Worst-case bounds: "
        f"col_sum={proof.max_col_sum} ({proof.max_col_sum.bit_length()}b), "
        f"d={proof.max_d_digit}, V_m={proof.max_v_limb}, V'_m={proof.max_vp_limb}, "
        f"top_carry={proof.max_v_top_carry}, acc_col={proof.max_acc_col_sum}, "
        f"carry_out={proof.max_carry_out}, out_limb={proof.max_out_limb}, "
        f"guard_limb={proof.max_guard_limb}"
    )
    print(f"Closure proof: {'PASS' if proof.closed else 'FAIL'}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Analyze bounds and generate golden vectors for fpga-csail2019."
    )
    parser.add_argument(
        "--preset",
        choices=sorted(PRESETS.keys()),
        default="csail3072_m6",
        help="Solver configuration preset (default: csail3072_m6)",
    )
    parser.add_argument(
        "--chunk-w",
        type=int,
        default=None,
        help="Override table chunk width c (default from preset)",
    )
    parser.add_argument(
        "--modulus-file",
        type=Path,
        default=None,
        help="Path to modulus file (decimal, 0x-hex, or JSON {'n': ...})",
    )
    parser.add_argument(
        "--steps",
        type=int,
        default=16,
        help="Number of sequential squaring iterations to emit (default: 16)",
    )
    parser.add_argument(
        "--w0",
        type=str,
        default="2",
        help="Initial value W(0) in decimal or 0x-hex (default: 2)",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=None,
        help="Directory to write vectors.json, initial_state.hex, expected_states.hex",
    )
    parser.add_argument(
        "--export-tables",
        action="store_true",
        help="Also write .mem lookup tables into <out-dir>/tables/ for TABLE_ROM_MODE=1",
    )
    parser.add_argument(
        "--analyze-only",
        action="store_true",
        help="Print bound proof and resource sizing without generating vectors",
    )
    args = parser.parse_args(argv)

    cfg: SolverConfig = PRESETS[args.preset]
    if args.chunk_w is not None:
        cfg = replace(cfg, table_chunk_w=args.chunk_w)

    if args.modulus_file is not None:
        modulus = load_modulus_from_file(args.modulus_file)
        is_synthetic = False
    else:
        modulus = get_default_modulus(cfg.mod_bits)
        is_synthetic = True

    model = RedundantSquarerModel(cfg, modulus)
    _print_analysis(model, is_synthetic=is_synthetic)

    proof = model.prove_bounds()
    if not proof.closed:
        return 1

    if args.analyze_only:
        return 0

    w0 = int(args.w0, 0) % modulus
    limbs = model.int_to_limbs(w0)
    ref_w = w0

    steps_data: list[dict[str, object]] = []
    expected_lines: list[str] = []
    init_line = _format_limbs_hex(limbs, cfg.limb_bits)

    for step_idx in range(1, args.steps + 1):
        res = model.square_mod(limbs, return_trace=(step_idx == 1))
        if step_idx == 1:
            limbs, trace = res  # type: ignore[misc]
        else:
            limbs = res  # type: ignore[assignment]
            trace = None

        ref_w = (ref_w * ref_w) % modulus
        hw_mod = model.canonicalize(limbs)
        if hw_mod != ref_w:
            raise RuntimeError(f"Mismatch at step {step_idx}: hw_mod != ref_w")

        expected_lines.append(_format_limbs_hex(limbs, cfg.limb_bits))
        step_entry: dict[str, object] = {
            "step": step_idx,
            "redundant_limbs_hex": [f"0x{x:05x}" for x in limbs],
            "canonical_hex": f"0x{hw_mod:x}",
        }
        if trace is not None:
            step_entry["first_iter_trace"] = trace
        steps_data.append(step_entry)

    print(f"Verified {args.steps} sequential squaring steps against pow(W, 2, n): OK")

    adv_in = [cfg.limb_max] * cfg.num_limbs
    adv_out = model.square_mod(adv_in)
    assert isinstance(adv_out, list)
    adv_ref = pow(model.limbs_to_int(adv_in), 2, modulus)
    if model.canonicalize(adv_out) != adv_ref:
        raise RuntimeError("Adversarial max-limb squaring mismatch")
    adv_line = _format_limbs_hex(adv_out, cfg.limb_bits)

    if args.out_dir is not None:
        args.out_dir.mkdir(parents=True, exist_ok=True)
        (args.out_dir / "initial_state.hex").write_text(init_line + "\n", encoding="utf-8")
        (args.out_dir / "expected_states.hex").write_text(
            "\n".join(expected_lines) + "\n", encoding="utf-8"
        )
        (args.out_dir / "adversarial_expected.hex").write_text(adv_line + "\n", encoding="utf-8")
        payload = {
            "preset": cfg.name,
            "is_synthetic_modulus": is_synthetic,
            "config": {
                "mod_bits": cfg.mod_bits,
                "limb_w": cfg.limb_w,
                "redundant_bits": cfg.redundant_bits,
                "num_limbs": cfg.num_limbs,
                "fold_factor": cfg.fold_factor,
                "table_chunk_w": cfg.table_chunk_w,
            },
            "modulus_hex": f"0x{modulus:x}",
            "w0_hex": f"0x{w0:x}",
            "steps": steps_data,
        }
        (args.out_dir / "vectors.json").write_text(
            json.dumps(payload, indent=2) + "\n", encoding="utf-8"
        )
        if args.export_tables:
            model.tables.export_mem(args.out_dir / "tables")
        print(f"Wrote vectors to {args.out_dir}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
