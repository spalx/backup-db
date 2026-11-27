#!/usr/bin/env bash
set -euo pipefail

if [ -z "${1:-}" ]; then
  echo "Usage: postgres-restore.sh <backup-file> [table]"
  exit 1
fi

source /app/fetch-backup.sh

BACKUP_FILE="$1"
TABLE="${2:-}"  # optional table to restore

fetch_backup "$BACKUP_FILE" backup.dump

# Build restore arguments
RESTORE_ARGS=(
  -d "$BKP_DB_NAME"
  --clean          # drops objects before restoring
  --no-owner       # avoid ownership issues
)

# If a specific table is provided
if [ -n "$TABLE" ]; then
  RESTORE_ARGS+=(--table "$TABLE")
fi

echo "Restoring PostgreSQL database..."

PGPASSWORD="$BKP_DB_PASSWORD" pg_restore \
  -h "$BKP_DB_HOST" \
  -p "$BKP_DB_PORT" \
  -U "$BKP_DB_USER" \
  "${RESTORE_ARGS[@]}" \
  "$RESTORE_FILE"

echo "Done."
