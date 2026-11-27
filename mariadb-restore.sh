#!/usr/bin/env bash
set -euo pipefail

if [ -z "${1:-}" ]; then
  echo "Usage: mariadb-restore.sh <backup-file>"
  exit 1
fi

source /app/fetch-backup.sh

BACKUP_FILE="$1"

fetch_backup "$BACKUP_FILE" backup.sql.gz

# The dump drops and recreates each of its tables, so every table in it returns to its state at backup time
echo "Restoring MariaDB database..."

gunzip -c "$RESTORE_FILE" | MYSQL_PWD="$BKP_DB_PASSWORD" mariadb \
  --host="$BKP_DB_HOST" \
  --port="$BKP_DB_PORT" \
  --user="$BKP_DB_USER" \
  --max-allowed-packet=64M \
  "$BKP_DB_NAME"

echo "Done."
