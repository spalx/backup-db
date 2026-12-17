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
  --if-exists      # in an empty database there is nothing to drop
  --no-owner       # avoid ownership issues
)

# If a specific table is provided
if [ -n "$TABLE" ]; then
  RESTORE_ARGS+=(--table "$TABLE")
fi

echo "Restoring PostgreSQL database..."

ERRORS="/tmp/bkp/errors"
RC=0
PGPASSWORD="$BKP_DB_PASSWORD" pg_restore \
  -h "$BKP_DB_HOST" \
  -p "$BKP_DB_PORT" \
  -U "$BKP_DB_USER" \
  "${RESTORE_ARGS[@]}" \
  "$RESTORE_FILE" 2>"$ERRORS" || RC=$?
cat "$ERRORS" >&2

# A Postgres older than this pg_restore refuses a setting it doesn't know. When nothing else was refused, all the data
# is there. The count is in pg_restore's last line, so a restore cut short never passes.
UNKNOWN_SETTING=$(grep -c 'unrecognized configuration parameter "transaction_timeout"' "$ERRORS" || true)
if [ "$RC" -eq 1 ] && [ "$UNKNOWN_SETTING" -gt 0 ] &&
  tail -n 1 "$ERRORS" | grep -q "errors ignored on restore: $UNKNOWN_SETTING\$"; then
  echo "That setting doesn't exist in this Postgres version and isn't needed. Nothing else was refused."
  RC=0
fi
[ "$RC" -eq 0 ] || exit "$RC"

echo "Done."
