# Reference Model (`model/`)

Zero-dependency Python 3 golden reference model, analytical non-overflow proof, and test vector / reduction-table generator for the `fpga-csail2019` redundant-limb multi-cycle modular squarer.

## Files

- [`params.py`](params.py) — `SolverConfig` presets (`tiny128`, `small256`, `csail3072_m6`, `csail3072_m4`), synthetic odd test moduli for bring-up, and `load_modulus_from_file()` (decimal, `0x`-hex, or JSON).
- [`solver_model.py`](solver_model.py) — `ReductionTables`, `RedundantSquarerModel` (symmetric column-paired multi-cycle squaring + 1-cycle-offset Horner table reduction), and `prove_bounds()` worst-case closure verification.
- [`gen_vectors.py`](gen_vectors.py) — CLI for printing bound proofs / `XCVU47P` DSP & URAM sizing, generating `vectors.json` / `.hex` test vectors, and exporting `$readmemh` `.mem` lookup tables for `TABLE_ROM_MODE = 1`.
- [`test_solver_model.py`](test_solver_model.py) — `unittest` suite covering analytical bound closure, DSP pair-coverage balance, sequential equivalence against `pow(W, 2, n)`, worst-case redundant inputs, and `.mem` / AXI-Lite write export.

## Usage

Run the unit test suite from the repository root:

```bash
python3 -m unittest discover -s model -v
```

Print analytical bounds and `XCVU47P` resource estimates for 3072-bit $M=6$ and $M=4$:

```bash
python3 -m model.gen_vectors --preset csail3072_m6 --analyze-only
python3 -m model.gen_vectors --preset csail3072_m4 --analyze-only
```

Generate test vectors and `.mem` tables using the official MIT CSAIL 2019 modulus $n$ (stored locally in a file, e.g. `csail2019_n.txt` in decimal, `0x`-hex, or `{"n": "..."}` JSON):

```bash
python3 -m model.gen_vectors \
  --preset csail3072_m6 \
  --modulus-file path/to/csail2019_n.txt \
  --steps 32 \
  --out-dir /tmp/csail_vecs \
  --export-tables
```

> **Note:** Built-in `TEST_MODULUS_128`, `TEST_MODULUS_256`, and `TEST_MODULUS_3072` in `params.py` are deterministic **synthetic** odd test moduli for verification only—not the official MIT CSAIL 2019 puzzle modulus.
