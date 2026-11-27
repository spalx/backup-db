#!/usr/bin/env bash
set -euo pipefail

if [ -z "${1:-}" ]; then
  echo "Usage: mongo-restore.sh <backup-file> [collection]"
  exit 1
fi

source /app/fetch-backup.sh

BACKUP_FILE="$1"
COLLECTION="${BKP_DB_NAME}.${2:-}"

fetch_backup "$BACKUP_FILE" backup.gz

RESTORE_ARGS=(
  --archive="$RESTORE_FILE"
  --gzip
  --drop
)

if [ -n "$COLLECTION" ]; then
  RESTORE_ARGS+=(--nsInclude="$COLLECTION")
fi

if [ "$BKP_DB_TYPE" = "mongo" ]; then

  echo "Restoring..."

  if [ -n "${BKP_MONGO_URI:-}" ]; then

    mongorestore \
      --uri="$BKP_MONGO_URI" \
      "${RESTORE_ARGS[@]}"

  else

    mongorestore \
      --host "$BKP_DB_HOST" \
      --port "$BKP_DB_PORT" \
      --username "$BKP_DB_USER" \
      --password "$BKP_DB_PASSWORD" \
      "${RESTORE_ARGS[@]}"

  fi

else
  echo "Unsupported BKP_DB_TYPE"
  exit 1
fi

echo "Done."
