# Playbook: Creating the AWS F2 Bitfile (DCP & AFI)

This playbook walks through provisioning a CPU-only **AWS FPGA Developer AMI** EC2 instance, copying `fpga-csail2019` to it, building the routed Vivado Design Checkpoint (`.Developer_CL.tar`) targeting **AWS EC2 F2 (`xcvu47p-fsvh2892-2-e`, Small Shell)**, and registering an Amazon FPGA Image (**AFI / AGFI**).

If an AI agent is running any part of this, also read [Working with AI Agents](#working-with-ai-agents).

> [!TIP]
> **Why build on a CPU instance instead of an F2 instance?**
> Vivado synthesis and place-and-route do not use FPGA hardware. Running the ~1–3 hour 3072-bit build on a memory-optimized compute instance (such as `r6i.4xlarge` with 128 GiB RAM) is much cheaper than keeping an `f2.6xlarge` idle during compilation. Once `aws ec2 describe-fpga-images` reports `available`, terminate the build instance and load the resulting **AGFI** onto an F2 instance using [`playbook_run_on_f2.md`](playbook_run_on_f2.md).

---

## Prerequisites

Run these local setup steps once before starting:

1. **AWS CLI 2.32 or later**, signed in with `aws login` (browser sign-in, temporary credentials). Signing in to the AWS website alone does not sign in the CLI. Ubuntu's `apt` package can be too old; if so, remove it and use Amazon's installer. Check with:

   ```bash
   aws --version
   aws sts get-caller-identity
   ```

   Use an IAM user or role. If the ARN ends in `:root`, you are using the root account, which has unlimited access.
2. **FPGA Developer AMI Marketplace subscription:** In the AWS Console, subscribe once to the **AWS FPGA Developer AMI** (Ubuntu or Rocky Linux) that supports F2 (`aws-fpga` `f2` branch).
3. **EC2 key pair:** An existing key pair and its `.pem` file (`chmod 400`).
4. **S3 bucket and instance role:** An S3 bucket in the same region as your build, plus an EC2 instance profile with `s3:PutObject`, `s3:GetObject`, `s3:ListBucket`, `ec2:CreateFpgaImage`, and `ec2:DescribeFpgaImages`. The build uploads its own results, so the instance needs S3 access.
5. **Changes committed locally:** The build uses a committed branch. It does not have to be pushed, because Step 3 copies it over SSH.

---

## Step 1: Launch an EC2 Build Instance (Local Terminal)

Run everything from the repository root. Settings go in `work/f2build.env` (`work/` is git-ignored) so that any terminal, or an agent whose shell forgets variables between commands, can reload them with `source work/f2build.env`.

```bash
mkdir -p work
cat > work/f2build.env <<'EOF'
export AWS_REGION="us-east-1"                 # F2-capable region
export AWS_PAGER=""
export KEY_NAME="<your-ec2-keypair>"
export KEY_PEM="$HOME/.ssh/<your-ec2-keypair>.pem"
export INSTANCE_PROFILE="<my-f2-build-role>"
export S3_BUCKET="<my-afi-bucket>"            # Same region as the build
export BUILD_REF="development"                # Branch to build
export RUN_TAG="run<N>"                       # New for every build
EOF
source work/f2build.env
```

Check that `RUN_TAG` is unused, so you don't overwrite an earlier run's results:

```bash
aws s3 ls "s3://${S3_BUCKET}/csail2019/"
```

Find recent AWS FPGA Developer AMIs and pick the latest Ubuntu F2 AMI (Run 12 used Ubuntu 1.19.4 with Vivado 2025.2):

```bash
aws ec2 describe-images \
  --owners aws-marketplace \
  --filters "Name=name,Values=*FPGA Developer AMI*" \
  --query 'reverse(sort_by(Images, &CreationDate))[:8].[ImageId,CreationDate,Name,RootDeviceName]' \
  --output table

echo 'export AMI_ID="<ami-from-table-above>"' >> work/f2build.env
```

Create a security group that allows SSH only from your current IP address. Do this once and reuse it. The groups that AWS Marketplace generates can allow SSH from anywhere (`0.0.0.0/0`), so avoid them.

```bash
source work/f2build.env
MY_IP="$(curl -fsS https://checkip.amazonaws.com)"
SG_ID="$(aws ec2 create-security-group \
  --group-name fpga-csail2019-builder-ssh \
  --description "SSH from one workstation IP" \
  --query GroupId --output text)"
aws ec2 authorize-security-group-ingress \
  --group-id "${SG_ID}" --protocol tcp --port 22 --cidr "${MY_IP}/32"
echo "export SG_ID=\"${SG_ID}\"" >> work/f2build.env
```

Launch an `r6i.4xlarge` (16 vCPUs / 128 GiB RAM) with a **250 GiB `gp3` root volume**. The user data stops the instance after 6 hours, so a stuck build cannot run up an open-ended bill:

```bash
source work/f2build.env
printf '#!/bin/bash\nshutdown -h +360 "6-hour cost limit"\n' > work/f2build_userdata.sh

INSTANCE_ID="$(aws ec2 run-instances \
  --image-id "${AMI_ID}" \
  --instance-type r6i.4xlarge \
  --key-name "${KEY_NAME}" \
  --security-group-ids "${SG_ID}" \
  --iam-instance-profile "Name=${INSTANCE_PROFILE}" \
  --instance-initiated-shutdown-behavior stop \
  --metadata-options HttpTokens=required \
  --user-data file://work/f2build_userdata.sh \
  --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":250,"VolumeType":"gp3"}}]' \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=fpga-csail2019-builder}]' \
  --query 'Instances[0].InstanceId' --output text)"
echo "export INSTANCE_ID=\"${INSTANCE_ID}\"" >> work/f2build.env

aws ec2 wait instance-running --instance-ids "${INSTANCE_ID}"
```

Add `--dry-run` to `run-instances` to check permissions and settings without launching. An error saying `Request would have succeeded` means it passed.

> [!NOTE]
> Some Rocky/Ubuntu AMIs use `/dev/xvda` instead of `/dev/sda1` for the root device. Check the `RootDeviceName` column if `run-instances` rejects `/dev/sda1`.

---

## Step 2: Set Up SSH

Write an SSH config for the build host. Rerun this after every stop/start, because the public IP changes:

```bash
source work/f2build.env
BUILD_IP="$(aws ec2 describe-instances --instance-ids "${INSTANCE_ID}" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)"
rm -f work/f2build_known_hosts
cat > work/f2build.ssh <<EOF
Host builder
  HostName ${BUILD_IP}
  User ubuntu
  IdentityFile ${KEY_PEM}
  UserKnownHostsFile ${PWD}/work/f2build_known_hosts
  StrictHostKeyChecking accept-new
  BatchMode yes
  ConnectTimeout 10
  ServerAliveInterval 20
EOF
```

Use `User rocky` for Rocky Linux AMIs. Then confirm that you can connect and that the cost limit is armed (SSH can take a minute to come up):

```bash
ssh -F work/f2build.ssh builder 'df -h / | tail -1; cat /run/systemd/shutdown/scheduled'
```

---

## Step 3: Copy the Code and Verify the Environment

1. **Copy `fpga-csail2019` over SSH.** The repository is private, so an HTTPS clone on the build host would need GitHub credentials. A git bundle avoids that and keeps the exact commit:

   ```bash
   source work/f2build.env
   git bundle create work/f2build.bundle "${BUILD_REF}"
   scp -F work/f2build.ssh work/f2build.bundle builder:
   ssh -F work/f2build.ssh builder \
     "git clone -b '${BUILD_REF}' f2build.bundle fpga-csail2019 && git -C fpga-csail2019 log --oneline -1"
   ```

   Compare the printed commit with `git log --oneline -1 "${BUILD_REF}"`. Uncommitted changes are not included.

2. **Clone `aws-fpga` (`f2` branch) and run its setup** (some Developer AMIs pre-populate it):

   ```bash
   ssh -F work/f2build.ssh builder 'bash -s' <<'EOF'
   [ -d ~/aws-fpga ] || git clone --depth 1 --branch f2 https://github.com/aws/aws-fpga.git ~/aws-fpga
   source /etc/profile.d/default_module.sh
   vivado -version | head -1
   # Always source hdk_setup.sh from inside ~/aws-fpga
   cd ~/aws-fpga && source ./hdk_setup.sh 2>&1 | tail -1
   EOF
   ```

   The last line should be `INFO: AWS HDK setup PASSED.`

3. **Preview the DCP build command:**

   ```bash
   ssh -F work/f2build.ssh builder './fpga-csail2019/aws/cl_csail2019/build/scripts/build_f2_afi.sh \
     --mode small_shell --flow BuildAll --place SSI_SpreadSLLs --phy-opt Explore --route Explore --dry-run'
   ```

---

## Step 4: Build the Encrypted Small Shell DCP (`.Developer_CL.tar`)

1. **Review build defines** in [`cl_csail2019_defines.vh`](../aws/cl_csail2019/design/cl_csail2019_defines.vh) and PCI IDs in [`cl_id_defines.vh`](../aws/cl_csail2019/design/cl_id_defines.vh) (`CSAIL_MOD_BITS=3072`, `CSAIL_FOLD_FACTOR=6`, `CSAIL_READ_PHASES=4`, `CSAIL_TABLE_ROM_MODE=1'b0`, `CSAIL_USE_CORE_MMCM=1`, `CSAIL_CLK_CFG_ID=4'd1` → `200.0 MHz` self-locking `clk_core` derived from `clk_hbm_ref`, `CYC_PER_ITER=75`, `387 URAM288`). No runtime `AWS_CLK_GEN` / `fpga_clkgen` initialization is required on `f2.6xlarge`.

2. **Create the build wrapper locally.** Whether timing passes or fails, it saves a full timing summary, uploads everything to S3, and stops the instance 30 minutes later. The 5-hour build limit leaves time to upload before the 6-hour cost limit:

   ```bash
   cat > work/timing_summary.tcl <<'EOF'
   # vivado -mode batch -source timing_summary.tcl -tclargs <routed.dcp> <out_dir>
   lassign $argv dcp out
   open_checkpoint $dcp
   report_timing_summary -max_paths 20 -file $out/timing_summary.rpt
   report_timing -delay_type max -max_paths 100 -path_type full_clock_expanded -file $out/setup_paths.rpt
   report_clock_utilization -file $out/clock_utilization.rpt
   report_design_analysis -congestion -file $out/congestion.rpt
   set wns [get_property SLACK [get_timing_paths -setup -max_paths 1]]
   set whs [get_property SLACK [get_timing_paths -hold -max_paths 1]]
   set f [open $out/SLACK w]; puts $f "WNS=$wns WHS=$whs"; close $f
   # Every failing setup path with real names, which the reports show as <hidden>
   set f [open $out/failing_paths.tsv w]
   puts $f "slack\tlevels\tstart\tend"
   foreach p [get_timing_paths -setup -max_paths 60000 -slack_lesser_than 0] {
     puts $f "[get_property SLACK $p]\t[get_property LOGIC_LEVELS $p]\t[get_property STARTPOINT_PIN $p]\t[get_property ENDPOINT_PIN $p]"
   }
   close $f
   EOF

   cat > work/run_build.sh <<'EOF'
   #!/bin/bash
   # run_build.sh <run_tag> <s3_bucket> [build_f2_afi.sh options...]
   tag=$1; dest="s3://$2/csail2019/$1"; shift 2
   opts=("$@"); set --   # Sourced setup scripts would otherwise see our options
   build=~/fpga-csail2019/aws/cl_csail2019/build; out=~/$tag
   mkdir -p "$out/timing"
   git -C ~/fpga-csail2019 log --oneline -1 > "$out/commit"
   source /etc/profile.d/default_module.sh
   pushd ~/aws-fpga >/dev/null; source ./hdk_setup.sh; popd >/dev/null

   timeout -k 2m 5h "$build/scripts/build_f2_afi.sh" "${opts[@]}" > "$out/build.log" 2>&1
   rc=$?   # 124 means the 5-hour limit was reached

   # Stop 30 minutes from now, but never later than the existing cost limit.
   limit=$(sed -n 's/^USEC=//p' /run/systemd/shutdown/scheduled 2>/dev/null)
   if [ -z "$limit" ] || [ $((limit / 1000000 - $(date +%s))) -gt 1800 ]; then
     sudo shutdown -h +30 "$tag finished"
   fi

   up=0
   cp "$build"/scripts/*.vivado.log "$out/" 2>/dev/null
   aws s3 cp --recursive --only-show-errors "$build/reports" "$dest/reports" || up=1
   aws s3 cp --recursive --only-show-errors "$build/checkpoints" "$dest/checkpoints" || up=1

   dcp=$(ls -t "$build"/checkpoints/*.post_route*.dcp 2>/dev/null | head -1)
   if [ -n "$dcp" ]; then
     timeout 20m vivado -mode batch -nojournal -log "$out/timing/vivado.log" \
       -source ~/timing_summary.tcl -tclargs "$dcp" "$out/timing" > /dev/null 2>&1
   fi
   aws s3 cp --recursive --only-show-errors "$out" "$dest/logs" || up=1
   echo "build_rc=$rc upload_rc=$up $(cat "$out/timing/SLACK" 2>/dev/null)" > "$out/DONE"
   aws s3 cp --only-show-errors "$out/DONE" "$dest/DONE"
   EOF
   ```

3. **Start the build** in a detached `tmux` session, so it survives a dropped connection or a closed laptop:

   ```bash
   source work/f2build.env
   scp -F work/f2build.ssh work/run_build.sh work/timing_summary.tcl builder:
   ssh -F work/f2build.ssh builder "chmod +x run_build.sh && tmux new -d -s build \
     \"./run_build.sh ${RUN_TAG} ${S3_BUCKET} --mode small_shell --flow BuildAll \
       --place SSI_SpreadSLLs --phy-opt Explore --route Explore\""
   ```

   To try other implementation directives, change the options, for example `--place SSI_SpreadLogic_high --phy-opt AggressiveExplore --route AggressiveExplore`. Add `--no-encrypt` for a diagnostic build with every name readable in the reports (rarely needed; see the tip below). On a host with [`just`](https://just.systems) installed, `just f2-build-dcp` runs the same build without the upload and shutdown.

4. **Check progress** (after a minute or two, to catch early errors, and then only occasionally):

   ```bash
   source work/f2build.env
   ssh -F work/f2build.ssh builder "cat ${RUN_TAG}/DONE 2>/dev/null; \
     grep '^AWS FPGA' ${RUN_TAG}/build.log | tail -3; grep -c '^ERROR' ${RUN_TAG}/build.log || true"
   ```

5. **Read the results from S3** once `DONE` exists. This works even after the instance has stopped:

   ```bash
   source work/f2build.env
   aws s3 cp "s3://${S3_BUCKET}/csail2019/${RUN_TAG}/DONE" -
   aws s3 ls "s3://${S3_BUCKET}/csail2019/${RUN_TAG}/checkpoints/"
   aws s3 cp --recursive "s3://${S3_BUCKET}/csail2019/${RUN_TAG}/logs/timing" "work/${RUN_TAG}_timing"
   ```

   Timing is met only if `WNS` and `WHS` are both zero or positive.

> [!TIP]
> **Path names show as `<hidden>`?** The default build encrypts the design, so timing reports hide cell and net names. The start and end register names are still readable through Tcl, and the wrapper saves them in `logs/timing/failing_paths.tsv`. Group that file by register, ignoring bit indexes, to see which signals cause most of the failure. Look at the whole list, not just the ten worst paths. Only if you need the names of the logic in between, add `--no-encrypt` to the `run_build.sh` command in Step 4.3 and rebuild with a new `RUN_TAG`, keeping the commit and directives the same.

> [!WARNING]
> **A `.Developer_CL.tar` does not mean timing passed.** The AWS build script packages the checkpoint even when timing fails, with only a warning. A checkpoint named `*.post_route.VIOLATED.dcp` means setup or hold failed. The HDK's own `*.post_route_timing.rpt` lists setup paths only, so use `timing_summary.rpt` for hold and total slack.

---

## Step 5: Register the AFI / AGFI

Only do this once timing is met. The build already uploaded the tarball, so register it from S3:

```bash
source work/f2build.env
PREFIX="csail2019/${RUN_TAG}"
if aws s3 ls "s3://${S3_BUCKET}/${PREFIX}/checkpoints/" | grep -q VIOLATED; then
  echo "Timing failed: do not create an AFI"
else
  TAR="$(aws s3 ls "s3://${S3_BUCKET}/${PREFIX}/checkpoints/" | awk '/Developer_CL.tar$/ {print $4}' | tail -1)"
  aws ec2 create-fpga-image \
    --name "cl_csail2019_${RUN_TAG}" \
    --description "CSAIL 2019 3072-bit modular squaring solver (small_shell)" \
    --input-storage-location "Bucket=${S3_BUCKET},Key=${PREFIX}/checkpoints/${TAR}" \
    --logs-storage-location "Bucket=${S3_BUCKET},Key=${PREFIX}/afi-logs/"
fi
```

If you have the build's checkpoints locally, `just f2-create-afi "${S3_BUCKET}"` uploads and registers the newest tarball instead, with the same timing check.

> [!CAUTION]
> **Overriding the timing check.** `just allow_timing_failure=1 f2-create-afi "${S3_BUCKET}"` registers a build that failed timing. AWS accepts it, and it can load, run, and even pass short tests, but some paths are too slow for the clock. Results can be wrong without any error, and can change with temperature, voltage, or the particular FPGA. Every squaring depends on the one before, so one wrong bit ruins the rest of the run. Use it only for debugging, such as checking register access. The AFI is named `..._TIMING_NOT_MET` so it is not mistaken for a good one.

Record both **`FpgaImageId` (`afi-...`)** and **`FpgaImageGlobalId` (`agfi-...`)**, then check until `State.Code` becomes `available` (typically 30–90 minutes):

```bash
aws ec2 describe-fpga-images \
  --fpga-image-ids "<afi-xxxxxxxxxxxxxxxxx>" \
  --query 'FpgaImages[0].{State:State,AFI:FpgaImageId,AGFI:FpgaImageGlobalId,Shell:ShellVersion}'
```

Wait until `State.Code` is `"available"` before relying on the AGFI on an F2 instance.

---

## Step 6: Stop or Terminate the Build Instance

| | Stop | Terminate |
| --- | --- | --- |
| When | Between timing runs | Timing is closed and the AFI is `available` |
| Cost afterwards | Disk only (roughly $0.65/day for 250 GiB) | None |
| Disk contents | Kept | **Permanently deleted** |

The wrapper stops the instance for you. Confirm it:

```bash
source work/f2build.env
aws ec2 describe-instances --instance-ids "${INSTANCE_ID}" \
  --query 'Reservations[0].Instances[0].State.Name' --output text
```

**To run another build on a stopped instance:** start it, redo Step 2 for the new IP address, and re-arm the cost limit, which only applies to the first boot:

```bash
source work/f2build.env
aws ec2 start-instances --instance-ids "${INSTANCE_ID}"
aws ec2 wait instance-running --instance-ids "${INSTANCE_ID}"
# ...redo Step 2, then:
ssh -F work/f2build.ssh builder 'sudo shutdown -h +360 "6-hour cost limit"'
```

Then set a new `RUN_TAG`, move the old `~/fpga-csail2019` aside on the build host, and repeat Steps 3 and 4.

**To terminate,** first check that the run's `DONE` file in S3 says `upload_rc=0`:

```bash
aws ec2 terminate-instances --instance-ids "${INSTANCE_ID}"
```

You are now ready to launch an `f2.6xlarge` instance, load your recorded `AGFI_ID`, and run [`sw.cli`](../sw/README.md) by following [`playbook_run_on_f2.md`](playbook_run_on_f2.md).

---

## Working with AI Agents

An AI coding agent can run most of this playbook. These notes cover how to split the work, what to tell the agent, and rules for the agent itself.

### Who does what

| You | The agent |
| --- | --- |
| Sign in with `aws login`; never paste keys into the chat | Check the sign-in and prerequisites without changing anything |
| Accept AWS Marketplace terms | Propose the exact launch settings and cost |
| Approve launching, each new paid build, creating an AFI, and terminating | Launch, copy the code, start and monitor the build |
| Decide on trade-offs such as a lower clock | Analyze timing and propose one change at a time |

Sign in with an IAM role limited to EC2, FPGA images, and the build bucket. The agent can do anything your sign-in allows, so don't use root.

### Starting prompt

Give the goal, the limits, and where to stop:

```text
Follow docs/playbook_bitfile_creation_on_aws.md, including "Working with AI Agents".
Goal: build <branch> as <run tag> and tell me whether it meets 200 MHz.
Budget: one r6i.4xlarge, one build, at most 6 hours.
Ask me before launching, starting another build, creating an AFI, or terminating.
```

To pick up later or in a new session: `Check <run tag>: read the results from S3 and analyze the timing.`

### Rules for the agent

**Running commands**
- Shell variables may not survive between commands. Start each one with `source work/f2build.env`.
- Use `ssh -F work/f2build.ssh builder '<command>'`. Avoid anything interactive, such as `watch`, attaching to `tmux`, or an SSH session left open.
- Always start builds detached (Step 4). A build started directly over SSH dies with the connection.
- Check for errors after a minute or two. Then wait with one background check for `DONE`, about once a minute, rather than repeatedly reading the log.
- If SSH stops working, check the instance state and S3 before assuming the build failed. It may have finished and stopped, or your IP address may have changed.
- Logs run to several megabytes. Search them with `grep` instead of reading them whole.

**Money and safety**
- State the instance type, hourly price, and time limit, and get approval before launching. Approval for one build does not cover the next.
- Never launch without the cost limit, and confirm that the instance has stopped after each run.
- Never open SSH to `0.0.0.0/0`. If the IP address changes, replace the old rule with the new address.
- Never put GitHub or AWS credentials on the build host. It uses its instance role.
- Never terminate the instance until the uploads are confirmed and the user agrees.

**Closing timing**
- Before paying for a build, run `just lint`, `just test-model`, `just test-sw`, `just sim-core`, `just sim-ocl`, and `just sim-cdc` locally. The full 3072-bit build needs far more memory than a typical workstation, but small designs can go through `just ooc-synth`.
- Change one thing per run, and commit it first so the result belongs to a known commit.
- Reports show path names as `<hidden>`. Use `failing_paths.tsv` to find the registers involved before proposing a `--no-encrypt` build, which costs money and needs approval.
- Report measured `WNS`, `TNS`, `WHS`, and `THS`, along with the worst paths and their clock skew. Say clearly when something is an estimate or has not been built.
- Add every run to the table in [`architecture.md`](architecture.md), including failures.
- Never hide a failure. Don't add false-path or multicycle exceptions, or lower the clock, just to get a pass. Propose the change and explain why it is safe.
- Never create an AFI from a `VIOLATED` checkpoint, and never set `allow_timing_failure=1` unless the user asks for it.

**Sharing the repository**
- The build host has its own copy, so editing locally during a build is safe.
- Give each parallel agent session its own git worktree.

---

## Troubleshooting

| Symptom | Likely Cause | Fix |
| --- | --- | --- |
| Vivado killed (`Exit 137` / `SIGKILL`) during `place_design` or `route_design` | Insufficient host RAM | Use `r6i.4xlarge` (128 GiB) or `r6i.8xlarge` (256 GiB) rather than <=32 GiB instances |
| `ERROR: Neither AWS_FPGA_REPO_DIR nor HDK_DIR is set` / `HDK_SHELL_DIR` unset | `hdk_setup.sh` not sourced from inside `~/aws-fpga`, or stale `/etc/profile.d/aws-f2.sh` default | Run `pushd ~/aws-fpga && source ./hdk_setup.sh && popd` (handled automatically by `just aws_fpga_dir=/path/to/aws-fpga f2-build-dcp`) |
| `ERROR: [Vivado 12-3330] encrypt 1735: Failed to encrypt` | Missing/mismatched IEEE 1735 encryption license or keyfile | Re-source `hdk_setup.sh`, confirm AWS Developer AMI Vivado license, or test with `just f2-build-dcp-debug` (`--no-encrypt`) |
| Post-route `WNS < 0` on 3072-bit `clk_core` (200 MHz) or `clk_main_a0` (250 MHz) | Cross-SLR routing / congestion between `squarer_slice` and `horner_reducer` | Keep `CSAIL_USE_CORE_MMCM=1` (200 MHz `clk_core`; Run 14 met timing with `SSI_SpreadSLLs / Explore / Explore`), or try `just place=SSI_SpreadLogic_high phy_opt=AggressiveExplore route=AggressiveExplore f2-build-dcp` |
| SSH times out | Your IP address changed, the instance stopped, or it has a new IP after a restart | Check the instance state, redo Step 2, and replace the old IP address in the security group |
| `git clone` on the build host asks for a username | The repository is private | Copy it with a git bundle (Step 3) |
| `create-fpga-image` fails with S3 access denied | Missing IAM permissions or S3 bucket in a different region | Ensure EC2 role/credentials allow S3 read/write and S3 bucket is in `${AWS_REGION}` |
