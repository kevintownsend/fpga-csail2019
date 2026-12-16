#!/usr/bin/env bash
set -euo pipefail

PRESET="small256"
TOP="csail2019_solver_core"
ROM_MODE="0"
READ_PHASES="1"
CLK_PERIOD="4.0"
THREADS="4"
DO_IMPL="0"
USE_F2_XDC="0"
PART="xcvu47p-fsvh2892-2-e"

usage() {
  cat <<EOF
Usage: $0 [--preset tiny128|small256|med512|csail3072_m6|csail3072_m4]
          [--top csail2019_solver_core|csail2019_ocl_top|squarer_slice|horner_reducer|reduction_table_bank]
          [--rom-mode 0|1] [--read-phases N] [--clk-period NS] [--threads N] [--do-impl] [--use-f2-xdc]
EOF
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --preset)
      PRESET="$2"
      shift 2
      ;;
    --top)
      TOP="$2"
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
    --clk-period)
      CLK_PERIOD="$2"
      shift 2
      ;;
    --threads)
      THREADS="$2"
      shift 2
      ;;
    --do-impl)
      DO_IMPL="1"
      shift
      ;;
    --use-f2-xdc)
      USE_F2_XDC="1"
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

case "${PRESET}" in
  tiny128)
    MOD_BITS=128
    FOLD_FACTOR=4
    CHUNK_W=8
    ;;
  small256)
    MOD_BITS=256
    FOLD_FACTOR=4
    CHUNK_W=9
    ;;
  med512)
    MOD_BITS=512
    FOLD_FACTOR=4
    CHUNK_W=9
    ;;
  csail3072_m6)
    MOD_BITS=3072
    FOLD_FACTOR=6
    CHUNK_W=9
    ;;
  csail3072_m4)
    MOD_BITS=3072
    FOLD_FACTOR=4
    CHUNK_W=9
    ;;
  *)
    echo "Unsupported preset: ${PRESET}" >&2
    exit 1
    ;;
esac

if [[ "${ROM_MODE}" != "0" && "${ROM_MODE}" != "1" ]]; then
  echo "Invalid --rom-mode: ${ROM_MODE} (must be 0 or 1)" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"
OUT_DIR="${REPO_ROOT}/work/ooc_${TOP}_${PRESET}_m${ROM_MODE}_p${READ_PHASES}"
if [[ "${USE_F2_XDC}" == "1" ]]; then
  OUT_DIR="${OUT_DIR}_f2xdc"
fi

mkdir -p "${OUT_DIR}"
cd "${OUT_DIR}"

echo "[run_ooc] Running Vivado OOC (part=${PART}, top=${TOP}, preset=${PRESET}, rom_mode=${ROM_MODE}, read_phases=${READ_PHASES}, clk=${CLK_PERIOD}ns, impl=${DO_IMPL})..."
vivado -mode batch -nojournal -log "${OUT_DIR}/vivado.log" \
  -source "${SCRIPT_DIR}/ooc_synth.tcl" \
  -tclargs \
    part "${PART}" \
    top "${TOP}" \
    mod_bits "${MOD_BITS}" \
    limb_w 16 \
    fold_factor "${FOLD_FACTOR}" \
    chunk_w "${CHUNK_W}" \
    read_phases "${READ_PHASES}" \
    rom_mode "${ROM_MODE}" \
    clk_period "${CLK_PERIOD}" \
    threads "${THREADS}" \
    do_impl "${DO_IMPL}" \
    use_f2_xdc "${USE_F2_XDC}" \
    out_dir "${OUT_DIR}" \
    repo_root "${REPO_ROOT}"
