# Host Software (`sw/`)

Host runtime software for configuring, controlling, checkpointing, and verifying the CSAIL 2019 FPGA solver on **AWS EC2 F2** instances (plus a bit-exact offline mock transport for local development).

## Architecture

- [`regs.py`](regs.py) — BAR0 OCL register offsets, bitmasks, and `BUILD_ID` / `CLK_CFG` / `STATUS` codecs matching [`csail2019_ocl_regs.sv`](../aws/cl_csail2019/design/csail2019_ocl_regs.sv) and [`csail2019_regs.h`](../aws/cl_csail2019/software/runtime/csail2019_regs.h).
- [`transport.py`](transport.py) — `Bar0Transport` abstraction with:
  - `AwsFpgaPciTransport`: `ctypes` binding to `aws/cl_csail2019/software/runtime/libcsail2019_pci.so` (`fpga_pci` / `fpga_mgmt` AppPF BAR0, including fast C `csail2019_load_table_burst` table streaming).
  - `MockOclTransport`: Behavioral BAR0 + `RedundantSquarerModel` simulator supporting runtime table reconstruction, `CHKPT_INT` pauses, `PAUSE_REQ`, atomic `CURR_ITER`, and `SOFT_RESET`.
- [`checkpoint.py`](checkpoint.py) — Atomic (`tmp` + `fsync` + `os.replace`) SHA-256 checksummed JSON checkpoints and canonicalization against `n`. Defines `CSAIL2019_MILESTONES` ($2^k$ for $28 \le k < 56$).
- [`driver.py`](driver.py) — `Csail2019Driver` orchestrating `load_tables`, milestone segmentation, periodic checkpointing, software spot-checking (`pow(W, 1 << delta, n)`), `SIGINT`/`SIGTERM` clean pause, and resume.
- [`cli.py`](cli.py) — Command-line runner (`python3 -m sw.cli`).

## CLI Usage

### Build the AWS F2 C Runtime Library

On an EC2 F2 instance (with AWS FPGA SDK sourced):

```bash
make -C aws/cl_csail2019/software/runtime all
./aws/cl_csail2019/software/runtime/test_csail2019 --slot 0 --info --status
```

For local compilation and testing without AWS FPGA SDK headers:

```bash
make -C aws/cl_csail2019/software/runtime MOCK=1 all test
```

### Live AWS EC2 F2 Run (Example)

Supply your own modulus file (decimal, `0x`-hex, or JSON `{"n": ...}`; built-in presets contain synthetic test moduli only):

```bash
python3 -m sw.cli --backend pci --slot 0 info

python3 -m sw.cli --backend pci --slot 0 run \
  --modulus-file /path/to/modulus_3072.txt \
  --target-iter 2**56 \
  --chkpt-interval 1000000000 \
  --milestones csail2019 \
  --chkpt-dir ./checkpoints_csail2019
```

Every `run` loads the reduction tables for its modulus first, because the card does not record which modulus its current tables are for. `--skip-tables` reuses them instead; use it only when the last run on the card had the same modulus. Images built with `TABLE_ROM_MODE=1` only work for the modulus they were built with.

To resume cleanly after an interruption or instance stop:

```bash
python3 -m sw.cli --backend pci --slot 0 run \
  --modulus-file /path/to/modulus_3072.txt \
  --resume ./checkpoints_csail2019/latest.json \
  --target-iter 2**56 \
  --chkpt-interval 1000000000 \
  --milestones csail2019 \
  --chkpt-dir ./checkpoints_csail2019
```

### Offline Mock & Checkpoint Verification

```bash
python3 -m sw.cli --backend mock --mock-preset tiny128 info
python3 -m sw.cli --backend mock --mock-preset tiny128 run \
  --target-iter 16 --chkpt-interval 3 --milestones 4,8,16 --chkpt-dir work/sw_cli_smoke
python3 -m sw.cli verify-checkpoint work/sw_cli_smoke/latest.json --preset tiny128
```

## Running Tests

```bash
make -C aws/cl_csail2019/software/runtime MOCK=1 clean all test
python3 -m unittest discover -s sw -v
```
