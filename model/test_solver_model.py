"""Unit tests for the fpga-csail2019 golden reference model."""

from __future__ import annotations

from dataclasses import replace
import json
from pathlib import Path
import random
import tempfile
import unittest

from model import (
    CSAIL2019_3072_M4,
    CSAIL2019_3072_M6,
    PRESETS,
    SMALL_256_M4,
    TINY_128_M4,
    RedundantSquarerModel,
    get_default_modulus,
    load_modulus_from_file,
)
from model.gen_vectors import main as gen_vectors_main


class SolverModelTest(unittest.TestCase):
    def test_bound_proof_closure_all_presets_and_chunk_widths(self) -> None:
        for preset in PRESETS.values():
            n = get_default_modulus(preset.mod_bits)
            for chunk_w in (8, 9):
                cfg = replace(preset, table_chunk_w=chunk_w)
                model = RedundantSquarerModel(cfg, n)
                proof = model.prove_bounds()
                self.assertTrue(
                    proof.closed,
                    f"Bound proof failed for {cfg.name} chunk_w={chunk_w}: {proof}",
                )
                self.assertEqual(proof.max_v_top_carry, 0)
                self.assertLessEqual(proof.max_vp_limb, cfg.limb_max)
                self.assertLessEqual(proof.max_out_limb, cfg.limb_max)
                self.assertLessEqual(proof.max_guard_limb, cfg.limb_max)

    def test_exhaustive_pair_coverage_and_dsp_balance(self) -> None:
        for preset in PRESETS.values():
            n = get_default_modulus(preset.mod_bits)
            model = RedundantSquarerModel(preset, n)
            proof = model.prove_bounds()
            expected_total = preset.num_limbs * (preset.num_limbs + 1) // 2
            self.assertEqual(proof.total_dsp_products, expected_total)
            self.assertLessEqual(
                max(proof.dsp_counts_per_cycle) - min(proof.dsp_counts_per_cycle),
                2,
                f"DSP counts unbalanced for {preset.name}: {proof.dsp_counts_per_cycle}",
            )

            # Verify square_slice runtime dsp_count matches analytical slice_pair_indices.
            sample_limbs = model.int_to_limbs(123456789)
            for m in range(preset.fold_factor):
                res = model.square_slice(sample_limbs, m)
                self.assertEqual(res.dsp_count, proof.dsp_counts_per_cycle[m])

    def _run_sequential_equivalence(self, cfg, steps: int) -> None:
        n = get_default_modulus(cfg.mod_bits)
        model = RedundantSquarerModel(cfg, n)
        w = 2 % n
        limbs = model.int_to_limbs(w)
        for step in range(1, steps + 1):
            limbs, trace = model.square_mod(limbs, return_trace=True)
            w = (w * w) % n
            self.assertEqual(
                model.canonicalize(limbs),
                w,
                f"Equivalence mismatch at step {step} for {cfg.name}",
            )
            self.assertEqual(len(trace["slices"]), cfg.fold_factor)
            self.assertEqual(len(trace["reduces"]), cfg.fold_factor)

    def test_sequential_equivalence_tiny_and_small(self) -> None:
        self._run_sequential_equivalence(TINY_128_M4, 200)
        self._run_sequential_equivalence(SMALL_256_M4, 200)

    def test_sequential_equivalence_3072_m6_and_m4(self) -> None:
        self._run_sequential_equivalence(CSAIL2019_3072_M6, 30)
        self._run_sequential_equivalence(CSAIL2019_3072_M4, 30)

    def test_adversarial_and_redundant_inputs(self) -> None:
        rng = random.Random(20190514)
        for cfg in (TINY_128_M4, CSAIL2019_3072_M6, CSAIL2019_3072_M4):
            n = get_default_modulus(cfg.mod_bits)
            model = RedundantSquarerModel(cfg, n)

            edge_cases: list[list[int]] = [
                [cfg.limb_max] * cfg.num_limbs,
                model.int_to_limbs(0),
                model.int_to_limbs(1),
                model.int_to_limbs(n - 1),
                model.int_to_limbs(n),
                model.int_to_limbs(2 * n - 1),
            ]
            for limbs in edge_cases:
                expected = pow(model.limbs_to_int(limbs), 2, n)
                out = model.square_mod(limbs)
                self.assertEqual(model.canonicalize(out), expected)

            # Random redundant encodings representing identical residues mod n.
            base_val = rng.randrange(0, n)
            expected = pow(base_val, 2, n)
            for _ in range(5):
                # Add random carries into redundant limbs while preserving value mod n.
                limbs = model.int_to_limbs(base_val + rng.choice([0, n, 2 * n]))
                for j in range(cfg.num_limbs - 1):
                    if limbs[j] >= (1 << cfg.limb_w) // 2 and limbs[j + 1] + 1 <= cfg.limb_max:
                        continue
                    delta = rng.randint(0, 1)
                    if delta and limbs[j + 1] >= 1 and limbs[j] + (1 << cfg.limb_w) <= cfg.limb_max:
                        limbs[j + 1] -= 1
                        limbs[j] += 1 << cfg.limb_w
                out = model.square_mod(limbs)
                self.assertEqual(model.canonicalize(out), expected)

    def test_table_export_axi_writes_and_modulus_loaders(self) -> None:
        cfg = TINY_128_M4
        n = get_default_modulus(cfg.mod_bits)
        model = RedundantSquarerModel(cfg, n)

        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            written = model.tables.export_mem(tmp_dir / "mem")
            manifest = json.loads((tmp_dir / "mem" / "tables_manifest.json").read_text())
            self.assertEqual(len(manifest["tables"]), model.tables.stats().num_tables)
            self.assertEqual(len(written), model.tables.stats().num_tables + 1)

            # Verify AXI write stream reconstructs exact entry 1 of table 0.
            axi_writes = list(model.tables.iter_axi_writes())
            words_per_entry = cfg.mod_bits // 32
            entry1_words = [
                wdata for (tsel, addr, _, wdata) in axi_writes if tsel == 0 and addr == 1
            ]
            self.assertEqual(len(entry1_words), words_per_entry)
            reconstructed = sum(w << (32 * i) for i, w in enumerate(entry1_words))
            self.assertEqual(reconstructed, (1 << cfg.mod_bits) % n)

            # Verify modulus file loaders (decimal, hex, JSON).
            dec_path = tmp_dir / "n.txt"
            hex_path = tmp_dir / "n.hex"
            json_path = tmp_dir / "n.json"
            dec_path.write_text(f"{n}\n", encoding="utf-8")
            hex_path.write_text(f"0x{n:x}\n", encoding="utf-8")
            json_path.write_text(json.dumps({"n": f"0x{n:x}"}), encoding="utf-8")
            self.assertEqual(load_modulus_from_file(dec_path), n)
            self.assertEqual(load_modulus_from_file(hex_path), n)
            self.assertEqual(load_modulus_from_file(json_path), n)

            # Smoke test gen_vectors CLI.
            vec_dir = tmp_dir / "vecs"
            rc = gen_vectors_main(
                [
                    "--preset",
                    "tiny128",
                    "--modulus-file",
                    str(hex_path),
                    "--steps",
                    "5",
                    "--out-dir",
                    str(vec_dir),
                    "--export-tables",
                ]
            )
            self.assertEqual(rc, 0)
            self.assertTrue((vec_dir / "vectors.json").is_file())
            self.assertTrue((vec_dir / "initial_state.hex").is_file())
            self.assertTrue((vec_dir / "expected_states.hex").is_file())
            self.assertTrue((vec_dir / "tables" / "tables_manifest.json").is_file())


if __name__ == "__main__":
    unittest.main()
