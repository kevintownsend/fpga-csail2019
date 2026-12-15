#!/usr/bin/env bash
set -euo pipefail

SIM="verilator"
PRESET="tiny128"
ROM_MODE="0"
READ_PHASES="1"
STEPS="20"

usage() {
  cat <<EOF
Usage: $0 [--sim verilator|xsim] [--preset tiny128|small256] [--rom-mode 0|1] [--read-phases N] [--steps N]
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
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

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
    echo "Unsupported preset for RTL sim: ${PRESET} (use tiny128 or small256)" >&2
    exit 1
    ;;
esac

if [[ "${ROM_MODE}" != "0" && "${ROM_MODE}" != "1" ]]; then
  echo "Invalid --rom-mode: ${ROM_MODE} (must be 0 or 1)" >&2
  exit 1
fi

WORK_DIR="${REPO_ROOT}/work/sim_${PRESET}_m${ROM_MODE}_p${READ_PHASES}_${SIM}"
VEC_DIR="${WORK_DIR}/vecs"
MEM_DIR="${VEC_DIR}/tables"

mkdir -p "${WORK_DIR}"

echo "[run_sim] Generating golden vectors and .mem tables for ${PRESET}..."
(
  cd "${REPO_ROOT}"
  python3 -m model.gen_vectors \
    --preset "${PRESET}" \
    --steps "${STEPS}" \
    --out-dir "${VEC_DIR}" \
    --export-tables
)

cat > "${WORK_DIR}/sim_defines.svh" <<EOF
\`define SIM_MOD_BITS       ${MOD_BITS}
\`define SIM_FOLD_FACTOR    ${FOLD_FACTOR}
\`define SIM_TABLE_CHUNK_W  ${TABLE_CHUNK_W}
\`define SIM_READ_PHASES    ${READ_PHASES}
\`define SIM_TABLE_ROM_MODE ${ROM_MODE}
\`define SIM_NUM_STEPS      ${STEPS}
\`define SIM_VEC_DIR        "${VEC_DIR}"
\`define SIM_MEM_DIR        "${MEM_DIR}"
EOF

RTL_FILES=(
  "${REPO_ROOT}/rtl/include/csail2019_pkg.sv"
  "${REPO_ROOT}/rtl/primitives/limb_mul_dsp48.sv"
  "${REPO_ROOT}/rtl/primitives/col_compressor.sv"
  "${REPO_ROOT}/rtl/primitives/tdp_ram_slice.sv"
  "${REPO_ROOT}/rtl/primitives/reduction_table_bank.sv"
  "${REPO_ROOT}/rtl/core/squarer_slice.sv"
  "${REPO_ROOT}/rtl/core/horner_reducer.sv"
  "${REPO_ROOT}/rtl/core/csail2019_solver_core.sv"
  "${REPO_ROOT}/sim/tb/tb_csail2019_solver_core.sv"
)

cd "${WORK_DIR}"

if [[ "${SIM}" == "verilator" ]]; then
  echo "[run_sim] Building & running with Verilator..."
  verilator --binary --timing -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
    -DHAVE_SIM_DEFINES "+incdir+${WORK_DIR}" \
    --top-module tb_csail2019_solver_core \
    --Mdir "${WORK_DIR}/obj_dir" \
    -o sim_bin \
    "${RTL_FILES[@]}"
  "${WORK_DIR}/obj_dir/sim_bin"
elif [[ "${SIM}" == "xsim" ]]; then
  echo "[run_sim] Building & running with Vivado xsim..."
  xvlog --sv -d HAVE_SIM_DEFINES -i "${WORK_DIR}" "${RTL_FILES[@]}"
  xelab --debug off --top tb_csail2019_solver_core -snapshot tb_snap
  xsim tb_snap -runall | tee "${WORK_DIR}/xsim.log"
  grep -q "\[TB\] ALL TESTS PASSED" "${WORK_DIR}/xsim.log"
else
  echo "Unknown simulator: ${SIM} (use verilator or xsim)" >&2
  exit 1
fi
