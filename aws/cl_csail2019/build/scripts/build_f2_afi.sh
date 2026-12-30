#!/usr/bin/env bash
set -euo pipefail

MODE="small_shell"
FLOW="BuildAll"
PLACE="SSI_SpreadLogic_high"
PHY_OPT="AggressiveExplore"
ROUTE="Explore"
NO_ENCRYPT="0"
DRY_RUN="0"
S3_BUCKET=""
S3_DCP_KEY=""
S3_LOGS_KEY=""

usage() {
  cat <<EOF
Usage: $0 [--mode small_shell|xdma_shell]
          [--flow BuildAll|SynthCL|ImplCL]
          [--place DIRECTIVE] [--phy-opt DIRECTIVE] [--route DIRECTIVE]
          [--no-encrypt] [--dry-run]
          [--s3-bucket BUCKET] [--s3-dcp-key PREFIX] [--s3-logs-key PREFIX]
EOF
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      MODE="$2"
      shift 2
      ;;
    --flow)
      FLOW="$2"
      shift 2
      ;;
    --place)
      PLACE="$2"
      shift 2
      ;;
    --phy-opt)
      PHY_OPT="$2"
      shift 2
      ;;
    --route)
      ROUTE="$2"
      shift 2
      ;;
    --no-encrypt)
      NO_ENCRYPT="1"
      shift
      ;;
    --dry-run)
      DRY_RUN="1"
      shift
      ;;
    --s3-bucket)
      S3_BUCKET="$2"
      shift 2
      ;;
    --s3-dcp-key)
      S3_DCP_KEY="$2"
      shift 2
      ;;
    --s3-logs-key)
      S3_LOGS_KEY="$2"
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

case "${MODE}" in
  small_shell|xdma_shell) ;;
  *)
    echo "Unsupported --mode: ${MODE}" >&2
    exit 1
    ;;
esac

case "${FLOW}" in
  BuildAll|SynthCL|ImplCL) ;;
  *)
    echo "Unsupported --flow: ${FLOW}" >&2
    exit 1
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CL_DIR_RESOLVED="$(cd "${SCRIPT_DIR}/../.." && pwd)"

export CL_DIR="${CL_DIR_RESOLVED}"
export CL_NAME="cl_csail2019"
if [[ "${NO_ENCRYPT}" == "1" ]]; then
  export NO_ENCRYPT="1"
fi

if [[ "${DRY_RUN}" == "0" ]]; then
  if [[ -z "${HDK_SHELL_DIR:-}" && -z "${HDK_COMMON_DIR:-}" ]]; then
    echo "ERROR: HDK_SHELL_DIR / HDK_COMMON_DIR is not set. Source hdk_setup.sh in aws-fpga first." >&2
    exit 1
  fi
fi

HDK_COMMON_RESOLVED="${HDK_COMMON_DIR:-${HDK_DIR:-${AWS_FPGA_REPO_DIR:-/path/to/aws-fpga}/hdk}/common}"
HDK_SHELL_RESOLVED="${HDK_SHELL_DIR:-${HDK_COMMON_RESOLVED}/shell_stable}"
BUILD_PY="${HDK_SHELL_RESOLVED}/build/scripts/aws_build_dcp_from_cl.py"

CMD=(
  python3 "${BUILD_PY}"
  -c "${CL_NAME}"
  -m "${MODE}"
  -f "${FLOW}"
  -p "${PLACE}"
  -o "${PHY_OPT}"
  -r "${ROUTE}"
)

if [[ "${NO_ENCRYPT}" == "1" ]]; then
  CMD+=(--no-encrypt)
fi

echo "CL_DIR=${CL_DIR}"
echo "CL_NAME=${CL_NAME}"
printf "Command:"
printf " %q" "${CMD[@]}"
printf "\n"

if [[ "${DRY_RUN}" == "1" ]]; then
  BUCKET_EX="${S3_BUCKET:-<my-afi-bucket>}"
  DCP_KEY_EX="${S3_DCP_KEY:-csail2019/dcp}"
  LOGS_KEY_EX="${S3_LOGS_KEY:-csail2019/logs}"
  cat <<EOF
[dry-run] Would symlink build_all.tcl and build_level_1_cl.tcl from ${HDK_SHELL_RESOLVED}/build/scripts/ into ${SCRIPT_DIR}
[dry-run] Next steps after .tar DCP generation:
  aws s3 cp ${CL_DIR}/build/checkpoints/*.Developer_CL.tar s3://${BUCKET_EX}/${DCP_KEY_EX}/
  aws ec2 create-fpga-image \\
    --name cl_csail2019_${MODE} \\
    --description "CSAIL 2019 3072-bit modular squaring solver (${MODE})" \\
    --input-storage-location Bucket=${BUCKET_EX},Key=${DCP_KEY_EX}/<dcp_tar_name>.Developer_CL.tar \\
    --logs-storage-location Bucket=${BUCKET_EX},Key=${LOGS_KEY_EX}/
EOF
  exit 0
fi

# Ensure AWS HDK build_all.tcl / build_level_1_cl.tcl are present in $CL_DIR/build/scripts/
ln -sfn "${HDK_SHELL_RESOLVED}/build/scripts/build_all.tcl" "${SCRIPT_DIR}/build_all.tcl"
ln -sfn "${HDK_SHELL_RESOLVED}/build/scripts/build_level_1_cl.tcl" "${SCRIPT_DIR}/build_level_1_cl.tcl"

cd "${SCRIPT_DIR}"
"${CMD[@]}"

if [[ -n "${S3_BUCKET}" ]]; then
  DCP_PREFIX="${S3_DCP_KEY:-csail2019/dcp}"
  LOGS_PREFIX="${S3_LOGS_KEY:-csail2019/logs}"
  TAR_FILE="$(ls -t "${CL_DIR}/build/checkpoints/"*.Developer_CL.tar | head -n 1)"
  TAR_BASENAME="$(basename "${TAR_FILE}")"
  aws s3 cp "${TAR_FILE}" "s3://${S3_BUCKET}/${DCP_PREFIX}/${TAR_BASENAME}"
  TAG="${TAR_BASENAME%.Developer_CL.tar}"
  if [[ ! -e "${CL_DIR}/build/checkpoints/${CL_NAME}.${TAG}.post_route.dcp" ]]; then
    echo "ERROR: build ${TAG} did not meet timing. Uploaded for analysis only; do not create an AFI from it." >&2
    exit 1
  fi
  echo "Run AFI creation:"
  echo "  aws ec2 create-fpga-image --name cl_csail2019_${MODE} --input-storage-location Bucket=${S3_BUCKET},Key=${DCP_PREFIX}/${TAR_BASENAME} --logs-storage-location Bucket=${S3_BUCKET},Key=${LOGS_PREFIX}/"
fi
