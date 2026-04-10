#!/usr/bin/env bash

set -euo pipefail

PURGE=0

usage() {
cat <<'EOH'
Usage:
  uninstall_vacuumdb_1c.sh [--purge]

Without --purge:
  removes unit/timer/scripts, keeps config and logs

With --purge:
  removes config and logs too
EOH
exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --purge) PURGE=1; shift ;;
    -h|--help) usage ;;
    *) echo "Unknown argument: $1" >&2; usage ;;
  esac
done

[[ $EUID -eq 0 ]] || { echo "Run as root" >&2; exit 1; }

systemctl disable --now vacuumdb-1c.timer 2>/dev/null || true
systemctl stop vacuumdb-1c.service 2>/dev/null || true

rm -f /etc/systemd/system/vacuumdb-1c.timer
rm -f /etc/systemd/system/vacuumdb-1c.service
rm -f /etc/logrotate.d/vacuumdb-1c
rm -f /usr/local/sbin/vacuumdb_1c_runner.sh

if [[ "$PURGE" -eq 1 ]]; then
  rm -rf /etc/vacuumdb-1c
  rm -rf /var/log/vacuumdb-1c
fi

systemctl daemon-reload

echo "Uninstalled."
