# Playbook: Running on AWS EC2 F2

This playbook walks through launching an **AWS EC2 `f2.6xlarge`** instance (single `XCVU47P`, slot `0`) in the same region as your `available` AGFI, building the C BAR0 runtime library (`libcsail2019_pci.so`), loading the AGFI, verifying bit-exact hardware execution, benchmarking throughput, and running long-lived checkpointed CSAIL 2019 workloads with clean pause/resume and S3 backup.

> [!TIP]
> **Verify before committing to a long run.**
> Always run the 64-iteration cryptographic spot-check (`pow(W, 2**delta, n)`) before starting a multi-day run, sync checkpoints off-instance (e.g., to S3), and stop or terminate the `f2.6xlarge` whenever idle.

---

## Prerequisites

1. **An `available` AGFI ID (`agfi-...`):** Built via [`playbook_bitfile_creation_on_aws.md`](playbook_bitfile_creation_on_aws.md) in the same AWS region where you will launch the F2 instance. Confirm readiness:

   ```bash
   aws ec2 describe-fpga-images \
     --region "${AWS_REGION}" \
     --fpga-image-ids "${AFI_ID}" \
     --query 'FpgaImages[0].{State:State,AFI:FpgaImageId,AGFI:FpgaImageGlobalId,Shell:ShellVersion}'
   ```

2. **AWS CLI v2, Key Pair, Security Group, and IAM Role (optional):** An EC2 key pair (`.pem`), a security group allowing inbound TCP port `22` (SSH) from your IP, and optionally an IAM instance profile with `s3:PutObject`, `s3:GetObject`, and `s3:ListBucket` for checkpoint backup.
3. **Production Modulus File (3072-bit odd composite $n$):** Accepted formats (via [`model/params.py`](../model/params.py)) are plain decimal text, `0x`-hex text, or JSON `{"n": ...}`.
   - Built-in presets such as `csail3072_m6` contain **synthetic test moduli only** — never the official MIT CSAIL 2019 modulus.
4. **F instance quota:** One `f2.6xlarge` needs `24` vCPUs of the "Running On-Demand F instances" quota (`L-74FC7D96`), which can be `0` on an account that has never used F instances. Check it early, because AWS may review an increase by hand:

   ```bash
   aws service-quotas get-service-quota \
     --region "${AWS_REGION}" \
     --service-code ec2 --quota-code L-74FC7D96 \
     --query 'Quota.Value'
   ```

---

## Step 1: Launch an EC2 `f2.6xlarge` Instance (Local Terminal)

Because modular squaring is strictly sequential ($W(i+1) = W(i)^2 \bmod n$), a single run uses one FPGA, so **`f2.6xlarge`** (1 `XCVU47P` FPGA at slot `0`) is the right instance size.

Launch the instance in the **same `AWS_REGION` as your AGFI**:

```bash
export AWS_REGION="us-east-1"          # Must match the AGFI region
export KEY_NAME="<your-ec2-keypair>"
export KEY_PEM="$HOME/.ssh/${KEY_NAME}.pem"
export SG_ID="<sg-xxxxxxxx>"           # Allows inbound SSH (port 22)
export INSTANCE_PROFILE="<my-f2-run-role>"  # Optional IAM role for S3 checkpoint sync
export AGFI_ID="<agfi-xxxxxxxxxxxxxxxxx>"

# Discover the latest AWS FPGA Developer AMI (Ubuntu or Rocky F2 AMI)
aws ec2 describe-images \
  --region "${AWS_REGION}" \
  --owners aws-marketplace \
  --filters "Name=name,Values=*FPGA Developer AMI*" \
  --query 'reverse(sort_by(Images, &CreationDate))[:5].[ImageId,CreationDate,Name]' \
  --output table
```

Launch `f2.6xlarge` with a **120 GiB `gp3` root volume**. That is the AMI's own disk size, and EC2 rejects a root volume smaller than the AMI's snapshot:

```bash
export AMI_ID="<ami-from-table-above>"

export F2_INSTANCE_ID=$(aws ec2 run-instances \
  --region "${AWS_REGION}" \
  --image-id "${AMI_ID}" \
  --instance-type f2.6xlarge \
  --key-name "${KEY_NAME}" \
  --security-group-ids "${SG_ID}" \
  --iam-instance-profile "Name=${INSTANCE_PROFILE}" \
  --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":120,"VolumeType":"gp3"}}]' \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=fpga-csail2019-runner}]' \
  --query 'Instances[0].InstanceId' \
  --output text)

echo "Launched F2 INSTANCE: ${F2_INSTANCE_ID}"

aws ec2 wait instance-running --region "${AWS_REGION}" --instance-ids "${F2_INSTANCE_ID}"

export F2_IP=$(aws ec2 describe-instances \
  --region "${AWS_REGION}" \
  --instance-ids "${F2_INSTANCE_ID}" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' \
  --output text)

echo "SSH target: ${F2_IP}"
```

> [!NOTE]
> Some Rocky/Ubuntu AMIs use `/dev/xvda` instead of `/dev/sda1` for the root device. Check `RootDeviceName` in `describe-images` if `run-instances` rejects `/dev/sda1`.

---

## Step 2: SSH In, Start `tmux`, and Clone Repositories

Connect to the instance (`ubuntu` for Ubuntu Developer AMIs, or `rocky` for Rocky Linux AMIs) and start a persistent `tmux` session:

```bash
ssh -i "${KEY_PEM}" ubuntu@"${F2_IP}"
tmux new -s f2run
```

Optional — install `just` so you can use the [`justfile`](../justfile) runtime shortcuts directly. Use `/usr/local/bin`: `sudo` ignores your own `PATH` on Ubuntu, so the `sudo -E just …` commands below can't find a copy in `~/.local/bin`:

```bash
curl --proto '=https' --tlsv1.2 -sSf https://just.systems/install.sh | sudo bash -s -- --to /usr/local/bin
```

Ensure `aws-fpga` (`f2` branch) is available at `~/aws-fpga`, then clone `fpga-csail2019`:

```bash
if [ ! -d "$HOME/aws-fpga" ]; then
  git clone --branch f2 --single-branch https://github.com/aws/aws-fpga.git "$HOME/aws-fpga"
else
  git -C "$HOME/aws-fpga" status -sb
fi

git clone https://github.com/kevintownsend/fpga-csail2019.git "$HOME/fpga-csail2019"
cd "$HOME/fpga-csail2019"
```

While the repository is private, that clone asks for a GitHub login. To avoid signing in on the instance, send your committed files from your **local terminal** instead (from the repository root, in the terminal used for Step 1):

```bash
git archive HEAD | ssh -i "${KEY_PEM}" ubuntu@"${F2_IP}" 'mkdir -p ~/fpga-csail2019 && tar x -C ~/fpga-csail2019'
```

---

## Step 3: Initialize the AWS FPGA SDK and Build `libcsail2019_pci.so`

Source `sdk_setup.sh` from inside `~/aws-fpga` (this builds/installs the `fpga_mgmt` / `fpga_pci` headers, libraries, and CLI tools including `fpga-load-local-image` and `fpga-describe-local-image`):

```bash
pushd ~/aws-fpga >/dev/null && source ./sdk_setup.sh && popd >/dev/null
```

Build the C11 BAR0 runtime shared library (`aws/cl_csail2019/software/runtime/libcsail2019_pci.so`) and bring-up utility (`test_csail2019`):

```bash
just f2-sw-build
```

*(Without `just`: `make -C aws/cl_csail2019/software/runtime all`.)*

> [!NOTE]
> **Root permissions for PCIe BAR0:** `fpga-load-local-image` and `fpga_pci_attach` on AppPF BAR0 require root (`sudo`). Run `test_csail2019`, `sw.cli`, and the `just` runtime recipes with `sudo -E`. On the Ubuntu AMI, `sudo` still replaces `PATH` and drops `LD_LIBRARY_PATH`. That is fine, because `sdk_setup.sh` installs the `fpga-*` tools and `libfpga_mgmt.so` where `sudo` finds them.

---

## Step 4: Load the AGFI onto Slot 0 and Verify PCIe Enumeration

Load your AGFI onto slot `0`:

```bash
export AGFI_ID="<agfi-xxxxxxxxxxxxxxxxx>"

just f2-load-afi "${AGFI_ID}"
```

*(Without `just`:)*

```bash
sudo fpga-clear-local-image -S 0
sudo fpga-load-local-image -S 0 -I "${AGFI_ID}"
sudo fpga-describe-local-image -S 0 -R -H
```

Confirm the output of `fpga-describe-local-image -S 0 -R -H` shows:
- `status`: **`loaded` (`0`)** with no error codes
- PCI IDs matching [`cl_id_defines.vh`](../aws/cl_csail2019/design/cl_id_defines.vh):
  - `CL_SH_ID0 = 0xF019_1D0F` (Vendor `0x1D0F`, Device `0xF019`)
  - `CL_SH_ID1 = 0x1D51_FEDC` (Subsystem Vendor `0xFEDC`, Subsystem ID `0x1D51`)
- Expected `clk_main_a0` frequency (**250 MHz** on Small Shell; the solver core runs on an internal self-locking **200.0 MHz** `clk_core` MMCM derived from `clk_hbm_ref`, requiring no runtime `fpga_clkgen` setup)

---

## Step 5: Hardware Bring-Up, Self-Test, and Bit-Exact Verification

### 5a. C BAR0 Register Check and Self-Test

```bash
sudo -E ./aws/cl_csail2019/software/runtime/test_csail2019 --slot 0 --info --status
sudo -E ./aws/cl_csail2019/software/runtime/test_csail2019 --slot 0 --selftest
```

Confirm:
- `BUILD_ID`: `magic=0xC5`, `ver=1`, `M=6`, `num_limbs=193`, `phases=4`, `chunk_w=9` (matching [`csail2019_regs.h`](../aws/cl_csail2019/software/runtime/csail2019_regs.h) and [`cl_csail2019_defines.vh`](../aws/cl_csail2019/design/cl_csail2019_defines.vh))
- `CLK_CFG`: `mod_bits=3072`, `cyc_per_iter=75`, `limb_w=16`, `r=1`, `clk_cfg_id=1` (`200.0 MHz`, `est@200MHz=2.67 M sq/s`)
  - Exception: the 192 MHz image `2026_12_30-011756` reports `cyc_per_iter=74` and still says `200.0 MHz`. Its real rate is `192 MHz / 74 = 2.59 M sq/s`.
- Final line: `ALL C RUNTIME TESTS PASSED` (validates `SOFT_RESET`, state limb R/W, `AUTO_INC_EN` table burst, `CHKPT_INT` pause/resume, and `DONE` at iteration 7)

The self-test leaves a few test words in the reduction tables and marks them valid, so `info` shows `tables_loaded=True` afterwards. This is harmless, because `sw.cli run` always loads its own tables.

### 5b. Python CLI Register Check

```bash
sudo -E just f2-info
# Or without just:
sudo -E python3 -m sw.cli --backend pci --slot 0 info
```

### 5c. 64-Iteration Bit-Exact Cryptographic Smoke Test

Run a short end-to-end test using the synthetic `csail3072_m6` test modulus so every 16-iteration checkpoint is verified directly in Python against `pow(W, 1 << delta, n)`:

```bash
sudo -E python3 -m sw.cli --backend pci --slot 0 run \
  --preset csail3072_m6 \
  --target-iter 64 \
  --chkpt-interval 16 \
  --milestones 16,32,64 \
  --spot-check-max 64 \
  --chkpt-dir ./work/f2_smoke
```

Every `run` first loads the reduction tables for its own modulus (2,580,480 words), which takes about 3 seconds.

Expect `Run COMPLETED: iter=64, milestones_hit=[16, 32, 64], ..., spot_checks_passed=4`. Verify the saved checkpoint JSON offline:

```bash
python3 -m sw.cli verify-checkpoint ./work/f2_smoke/latest.json --preset csail3072_m6
```

### 5d. Throughput Benchmark

Time a 10M-iteration run without checkpoint pauses to measure real hardware squarings/sec and compare against `est@200MHz` (`200 MHz / 75 = 2.67 M sq/s`) printed by `info`:

```bash
time sudo -E python3 -m sw.cli --backend pci --slot 0 run \
  --preset csail3072_m6 \
  --target-iter 10000000 \
  --chkpt-interval 0 \
  --milestones none \
  --skip-tables
```

`--skip-tables` reuses the tables from step 5c, so the time covers the squaring and not the table loading. The 200 MHz image `agfi-0ddd30d12d3c8ac7a` takes about 3.8 seconds, and measured `2.664 M sq/s` over a longer run.

> [!WARNING]
> Use `--skip-tables` only when the last run on this card used the same modulus. The card does not record which modulus its tables are for, and a mismatch gives wrong answers with no error unless checkpoints are close enough together (`--spot-check-max`, 64 by default) to be checked.

---

## Step 6: Prepare the Production Modulus and Start the Checkpointed Run

Verify your modulus file format (decimal, `0x`-hex, or JSON `{"n": ...}`), bit length (`3072`), and oddness:

```bash
python3 -c '
from model.params import load_modulus_from_file
n = load_modulus_from_file("/path/to/modulus_3072.txt")
print(f"bit_length={n.bit_length()}, odd={bool(n & 1)}")
assert 2 <= n < (1 << 3072) and (n & 1) == 1
'
```

Repeat the 64-iteration smoke test from step 5c with `--modulus-file /path/to/modulus_3072.txt` in place of `--preset csail3072_m6`.

Start the production run inside `tmux` with `--milestones csail2019` ($2^k$ for $28 \le k < 56$) and periodic hardware checkpoints (e.g., `10000000000` — about once an hour at `2.67 M sq/s`):

```bash
sudo -E just f2-run /path/to/modulus_3072.txt 2**56 10000000000 ./checkpoints_csail2019 csail2019
```

*(Without `just`:)*

```bash
sudo -E python3 -m sw.cli --backend pci --slot 0 run \
  --modulus-file /path/to/modulus_3072.txt \
  --target-iter 2**56 \
  --chkpt-interval 10000000000 \
  --milestones csail2019 \
  --chkpt-dir ./checkpoints_csail2019
```

At every periodic checkpoint, milestone, or clean pause, [`sw/checkpoint.py`](../sw/checkpoint.py) atomically writes (`tmp` + `fsync` + `os.replace`) SHA-256 checksummed JSON files under `--chkpt-dir`:
- `checkpoint_<iter>.json`
- `milestone_<iter>.json` (for exact CSAIL 2019 milestones $2^k$)
- `latest.json`

---

## Step 7: Monitoring, S3 Backup, Clean Pause, and Resume

> [!IMPORTANT]
> **Keep checkpoints off-instance.** Always replicate `./checkpoints_csail2019` to S3 (or another durable store) so an EC2 host termination or EBS failure never loses progress.

- **Sync checkpoints to S3 (run in a second `tmux` window):**

  ```bash
  export S3_BUCKET="<my-checkpoint-bucket>"
  while true; do
    aws s3 sync ./checkpoints_csail2019 "s3://${S3_BUCKET}/csail2019/checkpoints/"
    sleep 300
  done
  ```

- **Check live progress without interrupting the solver:** Inspect the `tmux` pane or read `./checkpoints_csail2019/latest.json` (do **not** launch a second concurrent `sw.cli` process against BAR0 while a run is active).

- **Clean pause (`SIGINT` / `SIGTERM`):** Press `Ctrl-C` once in the runner `tmux` window. `sw.cli` sends `PAUSE_REQ`, waits for the current squaring to stop cleanly, writes `checkpoint_<iter>.json` and `latest.json`, and exits with `Run PAUSED`.

- **Resume (on the same or a new `f2.6xlarge`):**
  1. On a fresh or rebooted instance, load the AGFI onto slot `0` first (`just f2-load-afi "${AGFI_ID}"`).
  2. Resume from `latest.json` (`sw.cli` validates `checksum_sha256`, `modulus_sha256`, hardware geometry, and `canonical_w_hex` before reloading tables and continuing):

     ```bash
     sudo -E just f2-resume \
       /path/to/modulus_3072.txt \
       ./checkpoints_csail2019/latest.json \
       2**56 10000000000 ./checkpoints_csail2019 csail2019
     ```

     *(Without `just`:)*

     ```bash
     sudo -E python3 -m sw.cli --backend pci --slot 0 run \
       --modulus-file /path/to/modulus_3072.txt \
       --resume ./checkpoints_csail2019/latest.json \
       --target-iter 2**56 \
       --chkpt-interval 10000000000 \
       --milestones csail2019 \
       --chkpt-dir ./checkpoints_csail2019
     ```

- **Offline checkpoint verification:**

  ```bash
  python3 -m sw.cli verify-checkpoint ./checkpoints_csail2019/latest.json \
    --modulus-file /path/to/modulus_3072.txt
  ```

  Add `--prev-checkpoint <earlier.json>` (with `--max-delta`) to verify a short checkpoint chain via `pow(W, 2**delta, n)`.

---

## Step 8: Clean Shutdown and Cost Control

1. Pause the active run cleanly (`Ctrl-C` once in `tmux`) and confirm `Run PAUSED` appears.
2. Run a final S3 sync and verify `latest.json` is intact:

   ```bash
   aws s3 sync ./checkpoints_csail2019 "s3://${S3_BUCKET}/csail2019/checkpoints/"
   python3 -m sw.cli verify-checkpoint ./checkpoints_csail2019/latest.json \
     --modulus-file /path/to/modulus_3072.txt
   ```

3. From your **local terminal**, stop or terminate the `f2.6xlarge` when idle:

   ```bash
   aws ec2 stop-instances --region "${AWS_REGION}" --instance-ids "${F2_INSTANCE_ID}"
   # Or, once checkpoints are backed up to S3:
   aws ec2 terminate-instances --region "${AWS_REGION}" --instance-ids "${F2_INSTANCE_ID}"
   ```

---

## Troubleshooting

| Symptom | Likely Cause | Fix |
| --- | --- | --- |
| `csail2019_open(slot=0) failed: -13` (`EACCES`) | Missing root permission to map PCIe AppPF BAR0 | Re-run with `sudo -E` and confirm slot `0` is loaded |
| `csail2019_open(slot=0) failed: -71` (`EPROTO`) | AGFI not loaded or wrong AGFI (`magic`/`version` mismatch) | Run `sudo fpga-describe-local-image -S 0 -R -H` and verify `loaded` with `0xF019` / `0x1D0F` |
| `FileNotFoundError: libcsail2019_pci.so` or `libfpga_mgmt.so: cannot open shared object file` | Runtime library not built, or `sdk_setup.sh` not run on this instance | Run `pushd ~/aws-fpga && source ./sdk_setup.sh && popd`, rebuild via `just f2-sw-build`, and invoke with `sudo -E` |
| `fpga-load-local-image` fails (`AFI not found` / invalid state) | Region mismatch or AFI not yet `available` | Confirm `f2.6xlarge` is in the same `AWS_REGION` as the AGFI and `describe-fpga-images` shows `available` |
| `Spot check mismatch` or `Hardware limb exceeded limb_max` | Tables for another modulus (`--skip-tables`, or an image built with `TABLE_ROM_MODE=1`), a timing violation in the AGFI build, or an unstable clock | Re-run without `--skip-tables`. If it still fails, check post-route `WNS`/`WHS` reports for the source DCP, verify `clk_main_a0` frequency, and re-run `test_csail2019 --selftest` |
| Solver left in `PAUSED` / `DONE` after an ungraceful exit | Previous process exited without resetting hardware | Run `sudo -E just f2-reset` (`python3 -m sw.cli --backend pci --slot 0 reset`) before restarting or resuming |
