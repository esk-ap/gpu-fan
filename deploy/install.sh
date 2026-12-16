#!/usr/bin/env bash
set -euo pipefail

SERVICE_NAME="gpu-fan"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PYTHON_SCRIPT="${PROJECT_DIR}/send_temperature.py"
UNIT_TEMPLATE="${SCRIPT_DIR}/gpu-fan.service.in"
UNIT_DEST="/etc/systemd/system/${SERVICE_NAME}.service"
LOG_FILE="/var/log/${SERVICE_NAME}.log"

if [[ ${EUID} -ne 0 ]]; then
  echo "ERROR: run this script with sudo: sudo $0" >&2
  exit 1
fi

if ! command -v systemctl >/dev/null 2>&1; then
  echo "ERROR: systemctl is not available on this system." >&2
  exit 1
fi

if [[ ! -f "${PYTHON_SCRIPT}" ]]; then
  echo "ERROR: Python script not found: ${PYTHON_SCRIPT}" >&2
  exit 1
fi

if [[ ! -f "${UNIT_TEMPLATE}" ]]; then
  echo "ERROR: systemd unit template not found: ${UNIT_TEMPLATE}" >&2
  exit 1
fi

PYTHON_BIN="$(command -v python3 || true)"
if [[ -z "${PYTHON_BIN}" ]]; then
  echo "ERROR: python3 not found in PATH." >&2
  exit 1
fi

if ! "${PYTHON_BIN}" -c "import serial" >/dev/null 2>&1; then
  echo "ERROR: pyserial is not installed for ${PYTHON_BIN}." >&2
  echo "Install it with: ${PYTHON_BIN} -m pip install pyserial" >&2
  exit 1
fi

if ! command -v nvidia-smi >/dev/null 2>&1; then
  echo "WARNING: nvidia-smi not found in PATH; the service will log errors until it is available." >&2
fi

TMP_UNIT="$(mktemp)"
trap 'rm -f "${TMP_UNIT}"' EXIT

sed \
  -e "s|@PROJECT_DIR@|${PROJECT_DIR}|g" \
  -e "s|@PYTHON_BIN@|${PYTHON_BIN}|g" \
  -e "s|@PYTHON_SCRIPT@|${PYTHON_SCRIPT}|g" \
  "${UNIT_TEMPLATE}" > "${TMP_UNIT}"

install -m 0644 "${TMP_UNIT}" "${UNIT_DEST}"

# Keep existing logs on reinstall, but make sure root can write the log file.
touch "${LOG_FILE}"
chmod 0640 "${LOG_FILE}"
chown root:root "${LOG_FILE}"

systemctl daemon-reload
systemctl enable "${SERVICE_NAME}.service"
systemctl restart "${SERVICE_NAME}.service"

echo
echo "Service ${SERVICE_NAME} installed and started."
echo "Status:   systemctl status ${SERVICE_NAME}"
echo "Journal:  journalctl -u ${SERVICE_NAME} -f"
echo "Log file: tail -f ${LOG_FILE}"
