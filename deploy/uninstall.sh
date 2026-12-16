#!/usr/bin/env bash
set -euo pipefail

SERVICE_NAME="gpu-fan"
UNIT_DEST="/etc/systemd/system/${SERVICE_NAME}.service"

if [[ ${EUID} -ne 0 ]]; then
  echo "ERROR: run this script with sudo: sudo $0" >&2
  exit 1
fi

systemctl disable --now "${SERVICE_NAME}.service" 2>/dev/null || true
rm -f "${UNIT_DEST}"
systemctl daemon-reload
systemctl reset-failed "${SERVICE_NAME}.service" 2>/dev/null || true

echo "Service ${SERVICE_NAME} removed."
echo "Log files /var/log/${SERVICE_NAME}.log* were kept."
