#!/usr/bin/env bash
set -euo pipefail

if [ -z "${1:-}" ]; then
  echo "Usage: mongo-restore.sh <backup-file> [collection]"
  exit 1
fi

source /app/encryption.sh

BACKUP_FILE="$1"
COLLECTION="${BKP_DB_NAME}.${2:-}"

# Read before anything else, so a missing key fails before the download and the restore
if [[ "$BACKUP_FILE" == *.age ]]; then
  IDENTITY=$(read_identity)
fi

TMP_DIR="/tmp/bkp"
mkdir -p "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT

S3_PATH="s3://${BKP_S3_BUCKET}/${BKP_S3_PREFIX}/${BKP_DB_NAME}/${BACKUP_FILE}"

echo "Downloading backup from:"
echo "$S3_PATH"

if [[ "$BACKUP_FILE" == *.age ]]; then
  aws s3 cp "$S3_PATH" "$TMP_DIR/backup.gz.age" \
    --endpoint-url "$BKP_S3_ENDPOINT"

  echo "Decrypting backup..."
  printf '%s\n' "$IDENTITY" | age -d -i - -o "$TMP_DIR/backup.gz" "$TMP_DIR/backup.gz.age"
  rm -f "$TMP_DIR/backup.gz.age"
else
  aws s3 cp "$S3_PATH" "$TMP_DIR/backup.gz" \
    --endpoint-url "$BKP_S3_ENDPOINT"
fi

RESTORE_ARGS=(
  --archive="$TMP_DIR/backup.gz"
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
