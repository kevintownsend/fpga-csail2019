# Playbook: Creating the AWS F2 Bitfile (DCP & AFI)

This playbook walks through provisioning a CPU-only **AWS FPGA Developer AMI** EC2 instance, cloning `aws-fpga` and `fpga-csail2019`, building the routed Vivado Design Checkpoint (`.Developer_CL.tar`) targeting **AWS EC2 F2 (`xcvu47p-fsvh2892-2-e`, Small Shell)**, and registering an Amazon FPGA Image (**AFI / AGFI**).

> [!TIP]
> **Why build on a CPU instance instead of an F2 instance?**
> Vivado synthesis and place-and-route do not use FPGA hardware. Running the ~1–3 hour 3072-bit build on a memory-optimized compute instance (such as `r6i.4xlarge` with 128 GiB RAM) is much cheaper than keeping an `f2.6xlarge` idle during compilation. Once `aws ec2 describe-fpga-images` reports `available`, terminate the build instance and load the resulting **AGFI** onto an F2 instance using [`playbook_run_on_f2.md`](playbook_run_on_f2.md).

---

## Prerequisites

Run these local setup steps once before starting:

1. **AWS CLI v2** installed and authenticated (`aws sts get-caller-identity`) targeting an F2-capable region (e.g., `us-east-1` or `us-west-2`).
2. **FPGA Developer AMI Marketplace subscription:** In the AWS Console, subscribe once to the **AWS FPGA Developer AMI** (Ubuntu or Rocky Linux) that supports F2 (`aws-fpga` `f2` branch).
3. **EC2 Key Pair & Security Group:** An existing key pair (`.pem`) and a security group allowing inbound TCP port `22` (SSH) from your IP.
4. **S3 Bucket & IAM Permissions:** An S3 bucket in the same region as your build (for DCP upload and AFI logs), plus an EC2 instance profile (or AWS credentials) with `s3:PutObject`, `s3:GetObject`, `ec2:CreateFpgaImage`, and `ec2:DescribeFpgaImages`.
5. **Repository pushed to GitHub:** Make sure your local commits are pushed so the EC2 build host can clone the latest code from `kevintownsend/fpga-csail2019`.

---

## Step 1: Launch an EC2 Build Instance (Local Terminal)

Set shell variables for your environment and discover the latest AWS FPGA Developer AMI in your region:

```bash
export AWS_REGION="us-east-1"          # Choose an F2-capable region
export KEY_NAME="<your-ec2-keypair>"   # EC2 Key Pair name
export KEY_PEM="$HOME/.ssh/${KEY_NAME}.pem"
export SG_ID="<sg-xxxxxxxx>"           # Security group allowing SSH (port 22)
export INSTANCE_PROFILE="<my-f2-build-role>"  # Optional IAM role for S3 + create-fpga-image

# Find recent AWS FPGA Developer AMIs (pick the latest Ubuntu or Rocky F2 AMI)
aws ec2 describe-images \
  --region "${AWS_REGION}" \
  --owners aws-marketplace \
  --filters "Name=name,Values=*FPGA Developer AMI*" \
  --query 'reverse(sort_by(Images, &CreationDate))[:5].[ImageId,CreationDate,Name]' \
  --output table
```

Launch a build instance (`r6i.4xlarge` gives 16 vCPUs / 128 GiB RAM, comfortably sized for full 3072-bit VU47P P&R) with a **250 GiB `gp3` root volume**:

```bash
export AMI_ID="<ami-from-table-above>"

export INSTANCE_ID=$(aws ec2 run-instances \
  --region "${AWS_REGION}" \
  --image-id "${AMI_ID}" \
  --instance-type r6i.4xlarge \
  --key-name "${KEY_NAME}" \
  --security-group-ids "${SG_ID}" \
  --iam-instance-profile "Name=${INSTANCE_PROFILE}" \
  --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":250,"VolumeType":"gp3"}}]' \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=fpga-csail2019-builder}]' \
  --query 'Instances[0].InstanceId' \
  --output text)

echo "Launched BUILD INSTANCE: ${INSTANCE_ID}"

aws ec2 wait instance-running --region "${AWS_REGION}" --instance-ids "${INSTANCE_ID}"

export BUILD_IP=$(aws ec2 describe-instances \
  --region "${AWS_REGION}" \
  --instance-ids "${INSTANCE_ID}" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' \
  --output text)

echo "SSH target: ${BUILD_IP}"
```

> [!NOTE]
> Some Rocky/Ubuntu AMIs use `/dev/xvda` instead of `/dev/sda1` for the root device. Check `RootDeviceName` in `describe-images` if `run-instances` rejects `/dev/sda1`.

---

## Step 2: SSH In and Start `tmux`

SSH into the instance (`ubuntu` for Ubuntu Developer AMIs, or `rocky` for Rocky Linux AMIs):

```bash
ssh -i "${KEY_PEM}" ubuntu@"${BUILD_IP}"
```

Start a persistent `tmux` session immediately so Vivado keeps running if your SSH connection drops:

```bash
tmux new -s f2build
```

Optional — install `just` on the build host so you can use the [`justfile`](../justfile) shortcuts directly (or run [`build_f2_afi.sh`](../aws/cl_csail2019/build/scripts/build_f2_afi.sh) directly without `just`):

```bash
curl --proto '=https' --tlsv1.2 -sSf https://just.systems/install.sh | bash -s -- --to ~/.local/bin
export PATH="$HOME/.local/bin:$PATH"
```

---

## Step 3: Clone Repositories and Verify the Environment

1. **Ensure `aws-fpga` (`f2` branch) is cloned at `~/aws-fpga`** (some Developer AMIs pre-populate it; otherwise clone it):

   ```bash
   if [ ! -d "$HOME/aws-fpga" ]; then
     git clone --branch f2 --single-branch https://github.com/aws/aws-fpga.git "$HOME/aws-fpga"
   else
     git -C "$HOME/aws-fpga" status -sb
   fi
   ```

2. **Clone `fpga-csail2019`:**

   ```bash
   git clone https://github.com/kevintownsend/fpga-csail2019.git "$HOME/fpga-csail2019"
   cd "$HOME/fpga-csail2019"
   ```

3. **Verify Vivado, `aws-fpga` (`hdk_setup.sh`), and preview the DCP build command:**

   ```bash
   just f2-check-env
   just f2-build-dry-run
   ```

   *(If you skipped installing `just`, run `./aws/cl_csail2019/build/scripts/build_f2_afi.sh --mode small_shell --flow BuildAll --place SSI_SpreadSLLs --phy-opt Explore --route Explore --dry-run`.)*

---

## Step 4: Build the Encrypted Small Shell DCP (`.Developer_CL.tar`)

1. **Review build defines** in [`cl_csail2019_defines.vh`](../aws/cl_csail2019/design/cl_csail2019_defines.vh) and PCI IDs in [`cl_id_defines.vh`](../aws/cl_csail2019/design/cl_id_defines.vh) (`CSAIL_MOD_BITS=3072`, `CSAIL_FOLD_FACTOR=6`, `CSAIL_READ_PHASES=4`, `CSAIL_TABLE_ROM_MODE=1'b0`, `CSAIL_USE_CORE_MMCM=1`, `CSAIL_CLK_CFG_ID=4'd1` → `200.0 MHz` self-locking `clk_core` derived from `clk_hbm_ref`, `CYC_PER_ITER=74`, `387 URAM288`). No runtime `AWS_CLK_GEN` / `fpga_clkgen` initialization is required on `f2.6xlarge`.

2. **Run the production Small Shell DCP build** (loads Vivado if needed, `pushd`s into `~/aws-fpga` to source `hdk_setup.sh`, and runs `aws_build_dcp_from_cl.py -c cl_csail2019 -m small_shell -f BuildAll -p SSI_SpreadSLLs -o Explore -r Explore`):

   ```bash
   just f2-build-dcp
   ```

   *Alternative options:*
   - For faster unencrypted debug builds inside the HDK: `just f2-build-dcp-debug`
   - To tune Vivado implementation directives: `just place=SSI_SpreadLogic_high phy_opt=AggressiveExplore route=AggressiveExplore f2-build-dcp` (or override `flow=SynthCL` / `flow=ImplCL`)
   - Without `just`:

     ```bash
     # Load Vivado if not already on PATH (Developer AMI module environment)
     [ -f /etc/profile.d/default_module.sh ] && source /etc/profile.d/default_module.sh
     # IMPORTANT: always source hdk_setup.sh from inside ~/aws-fpga before cd'ing back
     pushd ~/aws-fpga >/dev/null && source ./hdk_setup.sh && popd >/dev/null
     ./aws/cl_csail2019/build/scripts/build_f2_afi.sh \
       --mode small_shell --flow BuildAll \
       --place SSI_SpreadSLLs --phy-opt Explore --route Explore
     ```

3. **Inspect build logs, timing/utilization reports, and the output tarball:**

   Monitor the live Vivado log under `aws/cl_csail2019/build/scripts/*.vivado.log` and inspect final outputs under `aws/cl_csail2019/build/`:

   ```bash
   ls -lt aws/cl_csail2019/build/checkpoints/to_aws/*.Developer_CL.tar
   ls -lt aws/cl_csail2019/build/reports/
   ```

   Verify there are no setup (`WNS`) or hold (`WHS`) timing failures in the post-route timing report before creating the AFI.

---

## Step 5: Upload DCP to S3 and Register the AFI / AGFI

Set your S3 bucket name (in the same region as your build) and register the AFI:

```bash
export S3_BUCKET="<my-afi-bucket>"

just f2-create-afi "${S3_BUCKET}"
```

*(Without `just`: copy `aws/cl_csail2019/build/checkpoints/to_aws/*.Developer_CL.tar` to `s3://${S3_BUCKET}/csail2019/dcp/` and run `aws ec2 create-fpga-image` as printed by `just f2-build-dry-run`.)*

Record both **`FpgaImageId` (`afi-...`)** and **`FpgaImageGlobalId` (`agfi-...`)** returned by `create-fpga-image`, then poll until AFI generation completes (`State.Code` becomes `available`, typically 30–90 minutes):

```bash
export AFI_ID="<afi-xxxxxxxxxxxxxxxxx>"

watch -n 60 "aws ec2 describe-fpga-images \
  --region ${AWS_REGION} \
  --fpga-image-ids ${AFI_ID} \
  --query 'FpgaImages[0].{State:State,AFI:FpgaImageId,AGFI:FpgaImageGlobalId,Shell:ShellVersion}'"
```

Wait until `State.Code` is `"available"` before relying on the AGFI on an F2 instance.

---

## Step 6: Save Artifacts and Terminate the Build Instance

1. Optionally archive build reports and save your **`AFI_ID`** / **`AGFI_ID`** locally (or copy `aws/cl_csail2019/build/reports/` to S3 or `scp` back to your workstation).
2. From your **local terminal**, terminate the CPU build instance once the AFI shows `available` (so you stop paying for `r6i.4xlarge` + EBS):

```bash
aws ec2 terminate-instances --region "${AWS_REGION}" --instance-ids "${INSTANCE_ID}"
```

You are now ready to launch an `f2.6xlarge` instance, load your recorded `AGFI_ID`, and run [`sw.cli`](../sw/README.md) by following [`playbook_run_on_f2.md`](playbook_run_on_f2.md).

---

## Troubleshooting

| Symptom | Likely Cause | Fix |
| --- | --- | --- |
| Vivado killed (`Exit 137` / `SIGKILL`) during `place_design` or `route_design` | Insufficient host RAM | Use `r6i.4xlarge` (128 GiB) or `r6i.8xlarge` (256 GiB) rather than <=32 GiB instances |
| `ERROR: Neither AWS_FPGA_REPO_DIR nor HDK_DIR is set` / `HDK_SHELL_DIR` unset | `hdk_setup.sh` not sourced from inside `~/aws-fpga`, or stale `/etc/profile.d/aws-f2.sh` default | Run `pushd ~/aws-fpga && source ./hdk_setup.sh && popd` (handled automatically by `just aws_fpga_dir=/path/to/aws-fpga f2-build-dcp`) |
| `ERROR: [Vivado 12-3330] encrypt 1735: Failed to encrypt` | Missing/mismatched IEEE 1735 encryption license or keyfile | Re-source `hdk_setup.sh`, confirm AWS Developer AMI Vivado license, or test with `just f2-build-dcp-debug` (`--no-encrypt`) |
| Post-route `WNS < 0` on 3072-bit `clk_core` (200 MHz) or `clk_main_a0` (250 MHz) | Cross-SLR routing / congestion between `squarer_slice` and `horner_reducer` | Keep `CSAIL_USE_CORE_MMCM=1` (200 MHz `clk_core`; Run 10 proved 214.7 MHz), or try `just place=SSI_SpreadLogic_high phy_opt=AggressiveExplore route=AggressiveExplore f2-build-dcp` |
| `create-fpga-image` fails with S3 access denied | Missing IAM permissions or S3 bucket in a different region | Ensure EC2 role/credentials allow S3 read/write and S3 bucket is in `${AWS_REGION}` |
