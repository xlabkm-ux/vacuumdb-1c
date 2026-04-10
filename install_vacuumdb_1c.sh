#!/usr/bin/env bash

set -euo pipefail

DB_NAME=""
PG_BIN_DIR="/opt/pgpro/1c-17/bin"
ENABLE_NOW=1

usage() {
cat <<'EOH'
Usage:
  install_vacuumdb_1c.sh --db DB_NAME [--pg-bin DIR] [--no-enable]

Files expected in current directory:
  vacuumdb_1c_runner.sh
  vacuumdb-1c.conf
  vacuumdb-1c.service
  vacuumdb-1c.timer
  vacuumdb-1c.logrotate
EOH
exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --db) DB_NAME="$2"; shift 2 ;;
    --pg-bin) PG_BIN_DIR="$2"; shift 2 ;;
    --no-enable) ENABLE_NOW=0; shift ;;
    -h|--help) usage ;;
    *) echo "Unknown argument: $1" >&2; usage ;;
  esac
done

[[ $EUID -eq 0 ]] || { echo "Run as root" >&2; exit 1; }
[[ -n "$DB_NAME" ]] || { echo "--db is required" >&2; exit 1; }

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

install -d -m 0755 /usr/local/sbin
install -d -m 0750 /etc/vacuumdb-1c
install -d -m 0750 /var/log/vacuumdb-1c

install -m 0750 "$BASE_DIR/vacuumdb_1c_runner.sh" /usr/local/sbin/vacuumdb_1c_runner.sh
install -m 0640 "$BASE_DIR/vacuumdb-1c.conf" /etc/vacuumdb-1c/vacuumdb-1c.conf
install -m 0644 "$BASE_DIR/vacuumdb-1c.service" /etc/systemd/system/vacuumdb-1c.service
install -m 0644 "$BASE_DIR/vacuumdb-1c.timer" /etc/systemd/system/vacuumdb-1c.timer
install -m 0644 "$BASE_DIR/vacuumdb-1c.logrotate" /etc/logrotate.d/vacuumdb-1c

sed -i "s|^DATABASE_NAME=.*|DATABASE_NAME=\"${DB_NAME}\"|" /etc/vacuumdb-1c/vacuumdb-1c.conf
sed -i "s|^PG_BIN_DIR=.*|PG_BIN_DIR=\"${PG_BIN_DIR}\"|" /etc/vacuumdb-1c/vacuumdb-1c.conf

chown postgres:postgres /etc/vacuumdb-1c/vacuumdb-1c.conf
chown -R postgres:postgres /var/log/vacuumdb-1c

systemctl daemon-reload

if ! sudo -u postgres /usr/local/sbin/vacuumdb_1c_runner.sh \
      --config /etc/vacuumdb-1c/vacuumdb-1c.conf \
      --dry-run >/dev/null; then
  echo "WARNING: config validation failed"
fi

if ! command -v iostat >/dev/null 2>&1; then
  echo "WARN: iostat not found. Install sysstat if you need IO-based throttling."
fi

if [[ "$ENABLE_NOW" -eq 1 ]]; then
  systemctl enable --now vacuumdb-1c.timer
  echo "Installed and enabled: vacuumdb-1c.timer"
else
  echo "Installed only. Enable manually:"
  echo "  systemctl enable --now vacuumdb-1c.timer"
fi

echo "Dry run test:"
echo "  sudo -u postgres /usr/local/sbin/vacuumdb_1c_runner.sh --config /etc/vacuumdb-1c/vacuumdb-1c.conf --dry-run --verbose"
