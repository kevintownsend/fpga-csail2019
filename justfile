set shell := ["bash", "-euo", "pipefail", "-c"]

# Path to your aws-fpga (f2 branch) clone; override via AWS_FPGA_REPO_DIR or `just aws_fpga_dir=/path ...`
aws_fpga_dir := env_var_or_default("AWS_FPGA_REPO_DIR", env_var("HOME") + "/aws-fpga")
mode := "small_shell"
strategy := "TIMING"
slot := "0"

# List available recipes
default:
    @just --list

# ---------------------------------------------------------------------------
# AWS EC2 F2 HDK Build & AFI Creation
# ---------------------------------------------------------------------------

# Check aws-fpga (f2) and Vivado environment
f2-check-env:
    @if [[ ! -f "{{aws_fpga_dir}}/hdk_setup.sh" ]]; then \
      echo "ERROR: hdk_setup.sh not found under '{{aws_fpga_dir}}'. Set AWS_FPGA_REPO_DIR or pass aws_fpga_dir=/path/to/aws-fpga." >&2; \
      exit 1; \
    fi
    @command -v vivado >/dev/null || { echo "ERROR: vivado not found in PATH." >&2; exit 1; }
    @echo "aws-fpga: {{aws_fpga_dir}}"
    @echo "vivado  : $(command -v vivado)"

# Preview the exact aws_build_dcp_from_cl.py and AFI registration commands
f2-build-dry-run:
    ./aws/cl_csail2019/build/scripts/build_f2_afi.sh --mode "{{mode}}" --strategy "{{strategy}}" --dry-run

# Source hdk_setup.sh and build the Small Shell DCP (.tar) via aws_build_dcp_from_cl.py
f2-build-dcp *extra_args: f2-check-env
    #!/usr/bin/env bash
    set -euo pipefail
    set +u; source "{{aws_fpga_dir}}/hdk_setup.sh"; set -u
    ./aws/cl_csail2019/build/scripts/build_f2_afi.sh --mode "{{mode}}" --strategy "{{strategy}}" {{extra_args}}

# Foreground unencrypted DCP build for fast HDK debug in aws-fpga
f2-build-dcp-debug: f2-check-env
    #!/usr/bin/env bash
    set -euo pipefail
    set +u; source "{{aws_fpga_dir}}/hdk_setup.sh"; set -u
    ./aws/cl_csail2019/build/scripts/build_f2_afi.sh --mode "{{mode}}" --strategy "{{strategy}}" --no-encrypt --foreground

# Upload latest Developer_CL.tar to S3 and register an EC2 F2 AFI
f2-create-afi s3_bucket dcp_prefix="csail2019/dcp" logs_prefix="csail2019/logs":
    @TAR_FILE="$(ls -t aws/cl_csail2019/build/checkpoints/to_aws/*.Developer_CL.tar | head -n 1)"; \
    TAR_BASE="$(basename "${TAR_FILE}")"; \
    echo "Uploading ${TAR_FILE} -> s3://{{s3_bucket}}/{{dcp_prefix}}/${TAR_BASE}"; \
    aws s3 cp "${TAR_FILE}" "s3://{{s3_bucket}}/{{dcp_prefix}}/${TAR_BASE}"; \
    aws ec2 create-fpga-image \
      --name "cl_csail2019_{{mode}}" \
      --description "CSAIL 2019 3072-bit modular squaring solver ({{mode}})" \
      --input-storage-location "Bucket={{s3_bucket}},Key={{dcp_prefix}}/${TAR_BASE}" \
      --logs-storage-location "Bucket={{s3_bucket}},Key={{logs_prefix}}/"

# ---------------------------------------------------------------------------
# AWS EC2 F2 Runtime (Run on F2 Instance)
# ---------------------------------------------------------------------------

# Build libcsail2019_pci.so and test_csail2019 against AWS FPGA SDK (fpga_pci / fpga_mgmt)
f2-sw-build:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -f "{{aws_fpga_dir}}/sdk_setup.sh" ]]; then set +u; source "{{aws_fpga_dir}}/sdk_setup.sh"; set -u; fi
    make -C aws/cl_csail2019/software/runtime all

# Clear and load an AGFI onto the target F2 FPGA slot
f2-load-afi agfi:
    sudo fpga-clear-local-image -S "{{slot}}"
    sudo fpga-load-local-image -S "{{slot}}" -I "{{agfi}}"
    sudo fpga-describe-local-image -S "{{slot}}" -R -H

# Query BUILD_ID, CLK_CFG, and STATUS registers on live F2 hardware
f2-info:
    python3 -m sw.cli --backend pci --slot "{{slot}}" info

# Run the solver on live F2 hardware with a user-supplied modulus file
f2-run modulus_file target_iter="2**56" chkpt_interval="1000000000" chkpt_dir="./checkpoints_csail2019" milestones="csail2019":
    python3 -m sw.cli --backend pci --slot "{{slot}}" run \
      --modulus-file "{{modulus_file}}" \
      --target-iter "{{target_iter}}" \
      --chkpt-interval "{{chkpt_interval}}" \
      --milestones "{{milestones}}" \
      --chkpt-dir "{{chkpt_dir}}"

# Resume from an existing checkpoint JSON on live F2 hardware
f2-resume modulus_file resume_ckpt target_iter="2**56" chkpt_interval="1000000000" chkpt_dir="./checkpoints_csail2019" milestones="csail2019":
    python3 -m sw.cli --backend pci --slot "{{slot}}" run \
      --modulus-file "{{modulus_file}}" \
      --resume "{{resume_ckpt}}" \
      --target-iter "{{target_iter}}" \
      --chkpt-interval "{{chkpt_interval}}" \
      --milestones "{{milestones}}" \
      --chkpt-dir "{{chkpt_dir}}"

# Soft-reset the solver on live F2 hardware
f2-reset:
    python3 -m sw.cli --backend pci --slot "{{slot}}" reset

# ---------------------------------------------------------------------------
# Local Verification (No F2 Instance / aws-fpga Required)
# ---------------------------------------------------------------------------

# Run golden reference model unit tests
test-model:
    python3 -m unittest discover -s model -v

# Build mock C runtime and run host software unit tests
test-sw:
    make -C aws/cl_csail2019/software/runtime MOCK=1 clean all test
    python3 -m unittest discover -s sw -v

# Run solver core RTL simulation (sim=verilator|xsim, preset=tiny128|small256)
sim-core sim="verilator" preset="tiny128" rom_mode="0" read_phases="1":
    ./sim/scripts/run_sim.sh --sim "{{sim}}" --preset "{{preset}}" --rom-mode "{{rom_mode}}" --read-phases "{{read_phases}}"

# Run AXI4-Lite OCL wrapper simulation + cl_csail2019.sv lint
sim-ocl sim="verilator" preset="tiny128" rom_mode="0" read_phases="1":
    ./aws/cl_csail2019/verif/scripts/run_ocl_sim.sh --sim "{{sim}}" --preset "{{preset}}" --rom-mode "{{rom_mode}}" --read-phases "{{read_phases}}" --lint-cl

# Run Vivado OOC synthesis/P&R on XCVU47P
ooc-synth top="csail2019_ocl_top" preset="small256" clk_period="4.0" read_phases="1" extra_args="--do-impl --use-f2-xdc":
    ./aws/cl_csail2019/build/scripts/run_ooc.sh --top "{{top}}" --preset "{{preset}}" --read-phases "{{read_phases}}" --clk-period "{{clk_period}}" --threads 4 {{extra_args}}
