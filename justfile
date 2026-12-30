set shell := ["bash", "-euo", "pipefail", "-c"]

# Path to your aws-fpga (f2 branch) clone; override via `just aws_fpga_dir=/path ...`
aws_fpga_dir := env_var_or_default("AWS_FPGA_REPO_DIR", env_var("HOME") + "/aws-fpga")
mode := "small_shell"
flow := "BuildAll"
place := "SSI_SpreadSLLs"
phy_opt := "Explore"
route := "Explore"
slot := "0"
# Set to 1 to let f2-create-afi register a build that failed timing (debug only)
allow_timing_failure := "0"

# List available recipes
default:
    @just --list

# ---------------------------------------------------------------------------
# AWS EC2 F2 HDK Build & AFI Creation
# ---------------------------------------------------------------------------

# Check aws-fpga (f2) and Vivado environment (handles stale AWS_FPGA_REPO_DIR and module/settings64.sh)
f2-check-env:
    #!/usr/bin/env bash
    set -euo pipefail
    AWS_DIR="{{aws_fpga_dir}}"
    if [[ ! -f "${AWS_DIR}/hdk_setup.sh" && -f "${HOME}/aws-fpga/hdk_setup.sh" ]]; then
      AWS_DIR="${HOME}/aws-fpga"
    fi
    if [[ ! -f "${AWS_DIR}/hdk_setup.sh" ]]; then
      echo "ERROR: hdk_setup.sh not found under '{{aws_fpga_dir}}' or '${HOME}/aws-fpga'. Pass aws_fpga_dir=/path/to/aws-fpga." >&2
      exit 1
    fi
    if ! command -v vivado >/dev/null 2>&1; then
      if [[ -f /etc/profile.d/default_module.sh ]]; then
        set +u; source /etc/profile.d/default_module.sh; set -u
      fi
    fi
    if ! command -v vivado >/dev/null 2>&1; then
      for s in /opt/Xilinx/*/Vivado/settings64.sh /opt/Xilinx/Vivado/*/settings64.sh; do
        if [[ -f "$s" ]]; then set +u; source "$s"; set -u; break; fi
      done
    fi
    command -v vivado >/dev/null 2>&1 || { echo "ERROR: vivado not found in PATH." >&2; exit 1; }
    echo "aws-fpga: ${AWS_DIR}"
    echo "vivado  : $(command -v vivado)"

# Preview the exact aws_build_dcp_from_cl.py and AFI registration commands
f2-build-dry-run:
    ./aws/cl_csail2019/build/scripts/build_f2_afi.sh \
      --mode "{{mode}}" --flow "{{flow}}" \
      --place "{{place}}" --phy-opt "{{phy_opt}}" --route "{{route}}" \
      --dry-run

# Source hdk_setup.sh and build the Small Shell DCP (.tar) via aws_build_dcp_from_cl.py
f2-build-dcp *extra_args:
    #!/usr/bin/env bash
    set -euo pipefail
    AWS_DIR="{{aws_fpga_dir}}"
    if [[ ! -f "${AWS_DIR}/hdk_setup.sh" && -f "${HOME}/aws-fpga/hdk_setup.sh" ]]; then
      AWS_DIR="${HOME}/aws-fpga"
    fi
    if [[ ! -f "${AWS_DIR}/hdk_setup.sh" ]]; then
      echo "ERROR: hdk_setup.sh not found under '{{aws_fpga_dir}}' or '${HOME}/aws-fpga'." >&2
      exit 1
    fi
    if ! command -v vivado >/dev/null 2>&1; then
      if [[ -f /etc/profile.d/default_module.sh ]]; then
        set +u; source /etc/profile.d/default_module.sh; set -u
      fi
    fi
    if ! command -v vivado >/dev/null 2>&1; then
      for s in /opt/Xilinx/*/Vivado/settings64.sh /opt/Xilinx/Vivado/*/settings64.sh; do
        if [[ -f "$s" ]]; then set +u; source "$s"; set -u; break; fi
      done
    fi
    export AWS_FPGA_REPO_DIR="${AWS_DIR}"
    pushd "${AWS_DIR}" >/dev/null
    set +u; source ./hdk_setup.sh; set -u
    popd >/dev/null
    ./aws/cl_csail2019/build/scripts/build_f2_afi.sh \
      --mode "{{mode}}" --flow "{{flow}}" \
      --place "{{place}}" --phy-opt "{{phy_opt}}" --route "{{route}}" \
      {{extra_args}}

# Unencrypted DCP build for fast HDK debug in aws-fpga
f2-build-dcp-debug:
    just aws_fpga_dir="{{aws_fpga_dir}}" mode="{{mode}}" flow="{{flow}}" place="{{place}}" phy_opt="{{phy_opt}}" route="{{route}}" f2-build-dcp --no-encrypt

# Upload latest Developer_CL.tar to S3 and register an EC2 F2 AFI (refuses builds that failed timing)
f2-create-afi s3_bucket dcp_prefix="csail2019/dcp" logs_prefix="csail2019/logs":
    #!/usr/bin/env bash
    set -euo pipefail
    CKPT_DIR="aws/cl_csail2019/build/checkpoints"
    TAR_FILE="$(ls -t "${CKPT_DIR}"/*.Developer_CL.tar | head -n 1)"
    TAR_BASE="$(basename "${TAR_FILE}")"
    TAG="${TAR_BASE%.Developer_CL.tar}"
    AFI_NAME="cl_csail2019_{{mode}}"
    AFI_DESC="CSAIL 2019 3072-bit modular squaring solver ({{mode}})"
    # The HDK packages a .tar even when timing fails; only a clean *.post_route.dcp means timing was met.
    PROBLEM=""
    if [[ -e "${CKPT_DIR}/cl_csail2019.${TAG}.post_route.VIOLATED.dcp" ]]; then
      PROBLEM="build ${TAG} failed timing"
    elif [[ ! -e "${CKPT_DIR}/cl_csail2019.${TAG}.post_route.dcp" ]]; then
      PROBLEM="cannot confirm that build ${TAG} met timing (no post-route checkpoint in ${CKPT_DIR})"
    fi
    if [[ -n "${PROBLEM}" ]]; then
      if [[ "{{allow_timing_failure}}" != "1" ]]; then
        echo "ERROR: ${PROBLEM}. Not creating an AFI: it could load and run but give wrong results." >&2
        echo "To create one anyway for debugging: just allow_timing_failure=1 f2-create-afi {{s3_bucket}}" >&2
        exit 1
      fi
      echo "WARNING: ${PROBLEM}. Creating a debug-only AFI because allow_timing_failure=1." >&2
      AFI_NAME="${AFI_NAME}_TIMING_NOT_MET"
      AFI_DESC="TIMING NOT MET - debug only. ${AFI_DESC}"
    fi
    echo "Uploading ${TAR_FILE} -> s3://{{s3_bucket}}/{{dcp_prefix}}/${TAR_BASE}"
    aws s3 cp "${TAR_FILE}" "s3://{{s3_bucket}}/{{dcp_prefix}}/${TAR_BASE}"
    aws ec2 create-fpga-image \
      --name "${AFI_NAME}" \
      --description "${AFI_DESC}" \
      --input-storage-location "Bucket={{s3_bucket}},Key={{dcp_prefix}}/${TAR_BASE}" \
      --logs-storage-location "Bucket={{s3_bucket}},Key={{logs_prefix}}/"

# ---------------------------------------------------------------------------
# AWS EC2 F2 Runtime (Run on F2 Instance)
# ---------------------------------------------------------------------------

# Build libcsail2019_pci.so and test_csail2019 against AWS FPGA SDK (fpga_pci / fpga_mgmt)
f2-sw-build:
    #!/usr/bin/env bash
    set -euo pipefail
    AWS_DIR="{{aws_fpga_dir}}"
    if [[ ! -f "${AWS_DIR}/sdk_setup.sh" && -f "${HOME}/aws-fpga/sdk_setup.sh" ]]; then
      AWS_DIR="${HOME}/aws-fpga"
    fi
    if [[ -f "${AWS_DIR}/sdk_setup.sh" ]]; then set +u; source "${AWS_DIR}/sdk_setup.sh"; set -u; fi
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

# Run Python, shell, and Verilator RTL lint checks (mirrors GitHub Actions CI)
lint:
    #!/usr/bin/env bash
    set -euo pipefail
    python3 -m compileall -q model sw
    if command -v ruff >/dev/null 2>&1; then
      ruff check --line-length 120 --select E,F,W model sw
    else
      echo "[lint] ruff not installed; skipping Python style lint"
    fi
    SCRIPTS=(
      sim/scripts/run_sim.sh
      aws/cl_csail2019/verif/scripts/run_ocl_sim.sh
      aws/cl_csail2019/build/scripts/run_ooc.sh
      aws/cl_csail2019/build/scripts/build_f2_afi.sh
    )
    for s in "${SCRIPTS[@]}"; do
      bash -n "$s"
    done
    if command -v shellcheck >/dev/null 2>&1; then
      shellcheck -S warning "${SCRIPTS[@]}"
    else
      echo "[lint] shellcheck not installed; skipping shellcheck"
    fi
    ./aws/cl_csail2019/build/scripts/build_f2_afi.sh --dry-run
    CORE_RTL=(
      rtl/include/csail2019_pkg.sv
      rtl/primitives/limb_mul_dsp48.sv
      rtl/primitives/col_compressor.sv
      rtl/primitives/tdp_ram_slice.sv
      rtl/primitives/reduction_table_bank.sv
      rtl/core/squarer_slice.sv
      rtl/core/horner_reducer.sv
      rtl/core/csail2019_solver_core.sv
    )
    CL_RTL=(
      "${CORE_RTL[@]}"
      aws/cl_csail2019/design/csail2019_ocl_regs.sv
      aws/cl_csail2019/design/csail2019_ocl_top.sv
      aws/cl_csail2019/design/axi_lite_cdc_bridge.sv
      aws/cl_csail2019/design/cl_core_clk_gen.sv
      aws/cl_csail2019/design/cl_csail2019.sv
    )
    verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
      -GMOD_BITS=128 -GFOLD_FACTOR=4 -GTABLE_CHUNK_W=8 -GREAD_PHASES=1 \
      --top-module csail2019_solver_core \
      "${CORE_RTL[@]}"
    for rom_mode in 0 1; do
      for use_mmcm in 0 1; do
        verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
          -DCSAIL_MOD_BITS=128 -DCSAIL_FOLD_FACTOR=4 -DCSAIL_TABLE_CHUNK_W=8 \
          -DCSAIL_READ_PHASES=1 -DCSAIL_TABLE_ROM_MODE="${rom_mode}" \
          -DCSAIL_USE_CORE_MMCM="${use_mmcm}" \
          +incdir+aws/cl_csail2019/design +incdir+aws/cl_csail2019/verif/stubs \
          --top-module cl_csail2019 \
          "${CL_RTL[@]}"
      done
    done
    verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
      -DCSAIL_MOD_BITS=3072 -DCSAIL_FOLD_FACTOR=6 -DCSAIL_TABLE_CHUNK_W=9 \
      -DCSAIL_READ_PHASES=4 -DCSAIL_TABLE_ROM_MODE=0 -DCSAIL_USE_CORE_MMCM=1 \
      +incdir+aws/cl_csail2019/design +incdir+aws/cl_csail2019/verif/stubs \
      --top-module cl_csail2019 \
      "${CL_RTL[@]}"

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

# Run async AXI4-Lite CDC bridge simulation (250 MHz s_clk <-> 200 MHz m_clk)
sim-cdc sim="verilator":
    #!/usr/bin/env bash
    set -euo pipefail
    WORK_DIR="work/cdc_sim_{{sim}}"
    mkdir -p "${WORK_DIR}"
    FILES=(
      rtl/include/csail2019_pkg.sv
      rtl/primitives/limb_mul_dsp48.sv
      rtl/primitives/col_compressor.sv
      rtl/primitives/tdp_ram_slice.sv
      rtl/primitives/reduction_table_bank.sv
      rtl/core/squarer_slice.sv
      rtl/core/horner_reducer.sv
      rtl/core/csail2019_solver_core.sv
      aws/cl_csail2019/design/csail2019_ocl_regs.sv
      aws/cl_csail2019/design/csail2019_ocl_top.sv
      aws/cl_csail2019/design/axi_lite_cdc_bridge.sv
      aws/cl_csail2019/verif/tb/tb_axi_lite_cdc_bridge.sv
    )
    if [[ "{{sim}}" == "verilator" ]]; then
      verilator --binary --timing -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
        --top-module tb_axi_lite_cdc_bridge \
        --Mdir "${WORK_DIR}/obj_dir" \
        -o sim_bin \
        "${FILES[@]}"
      "${WORK_DIR}/obj_dir/sim_bin"
    elif [[ "{{sim}}" == "xsim" ]]; then
      cd "${WORK_DIR}"
      ABS_FILES=()
      for f in "${FILES[@]}"; do ABS_FILES+=("${OLDPWD}/${f}"); done
      xvlog --sv "${ABS_FILES[@]}"
      xelab --debug off --top tb_axi_lite_cdc_bridge -snapshot tb_cdc_snap
      xsim tb_cdc_snap -runall | tee xsim.log
      grep -q "\[TB\] ALL CDC TESTS PASSED" xsim.log
    else
      echo "Unknown simulator: {{sim}} (use verilator or xsim)" >&2
      exit 1
    fi

# Run Vivado OOC synthesis/P&R on XCVU47P
ooc-synth top="csail2019_ocl_top" preset="small256" clk_period="4.0" read_phases="1" extra_args="--do-impl --use-f2-xdc":
    ./aws/cl_csail2019/build/scripts/run_ooc.sh --top "{{top}}" --preset "{{preset}}" --read-phases "{{read_phases}}" --clk-period "{{clk_period}}" --threads 4 {{extra_args}}
