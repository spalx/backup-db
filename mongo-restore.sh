#!/usr/bin/env bash
set -euo pipefail

if [ -z "${1:-}" ]; then
  echo "Usage: mongo-restore.sh <backup-file> [collection]"
  exit 1
fi

if [ "$BKP_DB_TYPE" != "mongo" ]; then
  echo "Unsupported BKP_DB_TYPE"
  exit 1
fi

source /app/fetch-backup.sh

BACKUP_FILE="$1"
# Every collection when none is given. The filter stays on BKP_DB_NAME: a dump through a URI holds every database.
NAMESPACE="${BKP_DB_NAME}.${2:-*}"

fetch_backup "$BACKUP_FILE" backup.gz

if [ -n "${BKP_MONGO_URI:-}" ]; then
  CONNECTION_ARGS=(--uri="$BKP_MONGO_URI")
else
  CONNECTION_ARGS=(
    --host "$BKP_DB_HOST"
    --port "$BKP_DB_PORT"
    --username "$BKP_DB_USER"
    --password "$BKP_DB_PASSWORD"
  )
fi

RESTORE_ARGS=(
  "${CONNECTION_ARGS[@]}"
  --archive="$RESTORE_FILE"
  --gzip
  --drop
  --nsInclude="$NAMESPACE"
)

# mongorestore reports 0 documents and succeeds both for a namespace that matched nothing and for an empty
# collection; its dry run lists only the collections that matched.
if ! DRY_RUN=$(mongorestore "${RESTORE_ARGS[@]}" --dryRun -v 2>&1); then
  echo "$DRY_RUN" >&2
  exit 1
fi
if ! grep -q "found collection .* bson to restore" <<<"$DRY_RUN"; then
  echo "The backup holds no collection matching $NAMESPACE; nothing was restored" >&2
  exit 1
fi

echo "Restoring..."

mongorestore "${RESTORE_ARGS[@]}"

echo "Done."
