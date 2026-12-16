#!/usr/bin/env bash
set -euo pipefail

STRATEGY="TIMING"
MODE="small_shell"
NO_ENCRYPT="0"
FOREGROUND="0"
DRY_RUN="0"
S3_BUCKET=""
S3_DCP_KEY=""
S3_LOGS_KEY=""

usage() {
  cat <<EOF
Usage: $0 [--strategy DEFAULT|TIMING|EXPLORE|CONGESTION|BASIC]
          [--mode small_shell|xdma_shell]
          [--no-encrypt] [--foreground] [--dry-run]
          [--s3-bucket BUCKET] [--s3-dcp-key PREFIX] [--s3-logs-key PREFIX]
EOF
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --strategy)
      STRATEGY="$2"
      shift 2
      ;;
    --mode)
      MODE="$2"
      shift 2
      ;;
    --no-encrypt)
      NO_ENCRYPT="1"
      shift
      ;;
    --foreground)
      FOREGROUND="1"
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

case "${STRATEGY}" in
  DEFAULT|TIMING|EXPLORE|CONGESTION|BASIC) ;;
  *)
    echo "Unsupported --strategy: ${STRATEGY}" >&2
    exit 1
    ;;
esac

case "${MODE}" in
  small_shell|xdma_shell) ;;
  *)
    echo "Unsupported --mode: ${MODE}" >&2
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
  if [[ -z "${AWS_FPGA_REPO_DIR:-}" && -z "${HDK_DIR:-}" ]]; then
    echo "ERROR: Neither AWS_FPGA_REPO_DIR nor HDK_DIR is set. Source hdk_setup.sh in aws-fpga first." >&2
    exit 1
  fi
fi

HDK_COMMON_RESOLVED="${HDK_COMMON_DIR:-${HDK_DIR:-${AWS_FPGA_REPO_DIR:-/path/to/aws-fpga}/hdk}/common}"
BUILD_PY="${HDK_COMMON_RESOLVED}/shell_stable/build/scripts/aws_build_dcp_from_cl.py"

CMD=(
  python3 "${BUILD_PY}"
  -c "${CL_NAME}"
  --mode "${MODE}"
  --strategy "${STRATEGY}"
)

if [[ "${NO_ENCRYPT}" == "1" ]]; then
  CMD+=(--no-encrypt)
fi
if [[ "${FOREGROUND}" == "1" ]]; then
  CMD+=(--foreground)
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
[dry-run] Next steps after .tar DCP generation:
  aws s3 cp ${CL_DIR}/build/checkpoints/to_aws/*.Developer_CL.tar s3://${BUCKET_EX}/${DCP_KEY_EX}/
  aws ec2 create-fpga-image \\
    --name cl_csail2019_${MODE} \\
    --description "CSAIL 2019 3072-bit modular squaring solver (${MODE})" \\
    --input-storage-location Bucket=${BUCKET_EX},Key=${DCP_KEY_EX}/<dcp_tar_name>.Developer_CL.tar \\
    --logs-storage-location Bucket=${BUCKET_EX},Key=${LOGS_KEY_EX}/
EOF
  exit 0
fi

cd "${SCRIPT_DIR}"
"${CMD[@]}"

if [[ -n "${S3_BUCKET}" ]]; then
  DCP_PREFIX="${S3_DCP_KEY:-csail2019/dcp}"
  LOGS_PREFIX="${S3_LOGS_KEY:-csail2019/logs}"
  TAR_FILE="$(ls -t "${CL_DIR}/build/checkpoints/to_aws/"*.Developer_CL.tar | head -n 1)"
  TAR_BASENAME="$(basename "${TAR_FILE}")"
  aws s3 cp "${TAR_FILE}" "s3://${S3_BUCKET}/${DCP_PREFIX}/${TAR_BASENAME}"
  echo "Run AFI creation:"
  echo "  aws ec2 create-fpga-image --name cl_csail2019_${MODE} --input-storage-location Bucket=${S3_BUCKET},Key=${DCP_PREFIX}/${TAR_BASENAME} --logs-storage-location Bucket=${S3_BUCKET},Key=${LOGS_PREFIX}/"
fi
