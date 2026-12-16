#!/usr/bin/env bash
set -euo pipefail

SERVICE_NAME="gpu-fan"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SKETCH_DIR="${PROJECT_DIR}/fan_pwm_control"
FQBN="${ARDUINO_FQBN:-arduino:avr:uno}"
PORT="${ARDUINO_PORT:-}"
LOG_FILE="${GPU_FAN_LOG_FILE:-/var/log/gpu-fan.log}"
FOLLOW_LOG=1
SERVICE_INSTALLED=0
SERVICE_STOPPED=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Rebuild the Arduino sketch, stop the ${SERVICE_NAME} service, upload the
firmware, start the service again and follow its log file.

Options:
  --port PORT      Serial port (default: auto-detect single /dev/ttyUSB*)
  --fqbn FQBN      Arduino FQBN (default: ${FQBN})
  --log FILE       Log file to follow (default: ${LOG_FILE})
  --no-follow      Do not monitor the log after starting the service
  -h, --help       Show this help

Environment variables: ARDUINO_PORT, ARDUINO_FQBN, GPU_FAN_LOG_FILE
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port)
      PORT="${2:?--port requires a value}"
      shift 2
      ;;
    --fqbn)
      FQBN="${2:?--fqbn requires a value}"
      shift 2
      ;;
    --log)
      LOG_FILE="${2:?--log requires a value}"
      shift 2
      ;;
    --no-follow)
      FOLLOW_LOG=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if ! command -v arduino-cli >/dev/null 2>&1; then
  echo "ERROR: arduino-cli not found in PATH." >&2
  exit 1
fi

if [[ ! -d "${SKETCH_DIR}" ]]; then
  echo "ERROR: sketch directory not found: ${SKETCH_DIR}" >&2
  exit 1
fi

if [[ ${EUID} -ne 0 ]] && ! command -v sudo >/dev/null 2>&1; then
  echo "ERROR: run as root or install sudo." >&2
  exit 1
fi

run_privileged() {
  if [[ ${EUID} -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

detect_port() {
  local ports=()
  shopt -s nullglob
  ports=(/dev/ttyUSB*)
  shopt -u nullglob

  if [[ ${#ports[@]} -eq 0 ]]; then
    echo "ERROR: no /dev/ttyUSB* device found. Use --port to specify it." >&2
    return 1
  fi
  if [[ ${#ports[@]} -gt 1 ]]; then
    echo "ERROR: multiple serial ports found: ${ports[*]}. Use --port to select one." >&2
    return 1
  fi
  printf '%s\n' "${ports[0]}"
}

start_service() {
  if [[ ${SERVICE_STOPPED} -eq 1 ]]; then
    echo "Starting ${SERVICE_NAME}.service..."
    if ! run_privileged systemctl start "${SERVICE_NAME}.service"; then
      echo "WARNING: failed to start ${SERVICE_NAME}.service" >&2
    fi
    SERVICE_STOPPED=0
  fi
}

if command -v systemctl >/dev/null 2>&1; then
  if systemctl cat "${SERVICE_NAME}.service" >/dev/null 2>&1; then
    SERVICE_INSTALLED=1
  fi
else
  echo "WARNING: systemctl not found; skipping service management." >&2
fi

trap start_service EXIT

echo "Compiling ${SKETCH_DIR} for ${FQBN}..."
arduino-cli compile --fqbn "${FQBN}" "${SKETCH_DIR}"

if [[ -z "${PORT}" ]]; then
  PORT="$(detect_port)"
fi
echo "Using serial port ${PORT}."

if [[ ${SERVICE_INSTALLED} -eq 1 ]]; then
  echo "Stopping ${SERVICE_NAME}.service..."
  run_privileged systemctl stop "${SERVICE_NAME}.service"
  SERVICE_STOPPED=1
else
  echo "WARNING: ${SERVICE_NAME}.service is not installed; skipping stop/start." >&2
fi

echo "Uploading firmware to ${PORT}..."
arduino-cli upload -p "${PORT}" --fqbn "${FQBN}" "${SKETCH_DIR}"

start_service

if [[ ${FOLLOW_LOG} -eq 1 ]]; then
  echo "Following ${LOG_FILE} (Ctrl+C to stop)..."
  run_privileged tail -n 20 -F "${LOG_FILE}"
fi
