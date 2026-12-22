#!/usr/bin/env bash
set -euo pipefail

SIM="verilator"
PRESET="tiny128"
ROM_MODE="0"
READ_PHASES="1"
STEPS="20"
LINT_CL="0"

usage() {
  cat <<EOF
Usage: $0 [--sim verilator|xsim] [--preset tiny128|small256] [--rom-mode 0|1] [--read-phases N] [--steps N] [--lint-cl]
EOF
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sim)
      SIM="$2"
      shift 2
      ;;
    --preset)
      PRESET="$2"
      shift 2
      ;;
    --rom-mode)
      ROM_MODE="$2"
      shift 2
      ;;
    --read-phases)
      READ_PHASES="$2"
      shift 2
      ;;
    --steps)
      STEPS="$2"
      shift 2
      ;;
    --lint-cl)
      LINT_CL="1"
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"
DESIGN_DIR="${REPO_ROOT}/aws/cl_csail2019/design"
STUB_DIR="${REPO_ROOT}/aws/cl_csail2019/verif/stubs"

case "${PRESET}" in
  tiny128)
    MOD_BITS=128
    FOLD_FACTOR=4
    TABLE_CHUNK_W=8
    ;;
  small256)
    MOD_BITS=256
    FOLD_FACTOR=4
    TABLE_CHUNK_W=9
    ;;
  *)
    echo "Unsupported preset for OCL RTL sim: ${PRESET} (use tiny128 or small256)" >&2
    exit 1
    ;;
esac

if [[ "${ROM_MODE}" != "0" && "${ROM_MODE}" != "1" ]]; then
  echo "Invalid --rom-mode: ${ROM_MODE} (must be 0 or 1)" >&2
  exit 1
fi

WORK_DIR="${REPO_ROOT}/work/ocl_sim_${PRESET}_m${ROM_MODE}_p${READ_PHASES}_${SIM}"
VEC_DIR="${WORK_DIR}/vecs"
MEM_DIR="${VEC_DIR}/tables"

mkdir -p "${WORK_DIR}"

echo "[run_ocl_sim] Generating golden vectors and .mem tables for ${PRESET}..."
(
  cd "${REPO_ROOT}"
  python3 -m model.gen_vectors \
    --preset "${PRESET}" \
    --steps "${STEPS}" \
    --out-dir "${VEC_DIR}" \
    --export-tables
)

cat > "${WORK_DIR}/ocl_sim_defines.svh" <<EOF
\`define OCL_SIM_MOD_BITS       ${MOD_BITS}
\`define OCL_SIM_FOLD_FACTOR    ${FOLD_FACTOR}
\`define OCL_SIM_TABLE_CHUNK_W  ${TABLE_CHUNK_W}
\`define OCL_SIM_READ_PHASES    ${READ_PHASES}
\`define OCL_SIM_TABLE_ROM_MODE ${ROM_MODE}
\`define OCL_SIM_NUM_STEPS      ${STEPS}
\`define OCL_SIM_VEC_DIR        "${VEC_DIR}"
\`define OCL_SIM_MEM_DIR        "${MEM_DIR}"
EOF

CORE_RTL=(
  "${REPO_ROOT}/rtl/include/csail2019_pkg.sv"
  "${REPO_ROOT}/rtl/primitives/limb_mul_dsp48.sv"
  "${REPO_ROOT}/rtl/primitives/col_compressor.sv"
  "${REPO_ROOT}/rtl/primitives/tdp_ram_slice.sv"
  "${REPO_ROOT}/rtl/primitives/reduction_table_bank.sv"
  "${REPO_ROOT}/rtl/core/squarer_slice.sv"
  "${REPO_ROOT}/rtl/core/horner_reducer.sv"
  "${REPO_ROOT}/rtl/core/csail2019_solver_core.sv"
  "${DESIGN_DIR}/csail2019_ocl_regs.sv"
  "${DESIGN_DIR}/csail2019_ocl_top.sv"
)

TB_FILES=(
  "${CORE_RTL[@]}"
  "${REPO_ROOT}/aws/cl_csail2019/verif/tb/tb_csail2019_ocl_top.sv"
)

cd "${WORK_DIR}"

if [[ "${SIM}" == "verilator" ]]; then
  if [[ "${LINT_CL}" == "1" ]]; then
    echo "[run_ocl_sim] Linting cl_csail2019.sv with Verilator (stubbed cl_ports.vh)..."
    verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
      -DCSAIL_MOD_BITS="${MOD_BITS}" \
      -DCSAIL_FOLD_FACTOR="${FOLD_FACTOR}" \
      -DCSAIL_TABLE_CHUNK_W="${TABLE_CHUNK_W}" \
      -DCSAIL_READ_PHASES="${READ_PHASES}" \
      -DCSAIL_TABLE_ROM_MODE="${ROM_MODE}" \
      -DCSAIL_MEM_DIR="\"${MEM_DIR}\"" \
      "+incdir+${DESIGN_DIR}" "+incdir+${STUB_DIR}" \
      --top-module cl_csail2019 \
      "${CORE_RTL[@]}" \
      "${DESIGN_DIR}/axi_lite_cdc_bridge.sv" \
      "${DESIGN_DIR}/cl_core_clk_gen.sv" \
      "${DESIGN_DIR}/cl_csail2019.sv"
  fi

  echo "[run_ocl_sim] Building & running OCL TB with Verilator..."
  verilator --binary --timing -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
    -DHAVE_OCL_SIM_DEFINES "+incdir+${WORK_DIR}" \
    --top-module tb_csail2019_ocl_top \
    --Mdir "${WORK_DIR}/obj_dir" \
    -o sim_bin \
    "${TB_FILES[@]}"
  "${WORK_DIR}/obj_dir/sim_bin"
elif [[ "${SIM}" == "xsim" ]]; then
  if [[ "${LINT_CL}" == "1" ]]; then
    echo "[run_ocl_sim] Compiling & elaborating cl_csail2019.sv with Vivado xsim (stubbed cl_ports.vh)..."
    xvlog --sv \
      -d CSAIL_MOD_BITS="${MOD_BITS}" \
      -d CSAIL_FOLD_FACTOR="${FOLD_FACTOR}" \
      -d CSAIL_TABLE_CHUNK_W="${TABLE_CHUNK_W}" \
      -d CSAIL_READ_PHASES="${READ_PHASES}" \
      -d CSAIL_TABLE_ROM_MODE="${ROM_MODE}" \
      -d CSAIL_MEM_DIR="\"${MEM_DIR}\"" \
      -i "${DESIGN_DIR}" -i "${STUB_DIR}" \
      "${CORE_RTL[@]}" \
      "${DESIGN_DIR}/axi_lite_cdc_bridge.sv" \
      "${DESIGN_DIR}/cl_core_clk_gen.sv" \
      "${DESIGN_DIR}/cl_csail2019.sv"
    xelab --debug off --top cl_csail2019 -snapshot cl_lint_snap
  fi

  echo "[run_ocl_sim] Building & running OCL TB with Vivado xsim..."
  xvlog --sv -d HAVE_OCL_SIM_DEFINES -i "${WORK_DIR}" "${TB_FILES[@]}"
  xelab --debug off --top tb_csail2019_ocl_top -snapshot tb_ocl_snap
  xsim tb_ocl_snap -runall | tee "${WORK_DIR}/xsim.log"
  grep -q "\[TB\] ALL OCL TESTS PASSED" "${WORK_DIR}/xsim.log"
else
  echo "Unknown simulator: ${SIM} (use verilator or xsim)" >&2
  exit 1
fi
