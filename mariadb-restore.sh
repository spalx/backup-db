#!/usr/bin/env bash
set -euo pipefail

if [ -z "${1:-}" ]; then
  echo "Usage: mariadb-restore.sh <backup-file>"
  exit 1
fi

source /app/encryption.sh

BACKUP_FILE="$1"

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
  aws s3 cp "$S3_PATH" "$TMP_DIR/backup.sql.gz.age" \
    --endpoint-url "$BKP_S3_ENDPOINT"

  echo "Decrypting backup..."
  printf '%s\n' "$IDENTITY" | age -d -i - -o "$TMP_DIR/backup.sql.gz" "$TMP_DIR/backup.sql.gz.age"
  rm -f "$TMP_DIR/backup.sql.gz.age"
else
  aws s3 cp "$S3_PATH" "$TMP_DIR/backup.sql.gz" \
    --endpoint-url "$BKP_S3_ENDPOINT"
fi

# The dump drops and recreates each of its tables, so every table in it returns to its state at backup time
echo "Restoring MariaDB database..."

gunzip -c "$TMP_DIR/backup.sql.gz" | MYSQL_PWD="$BKP_DB_PASSWORD" mariadb \
  --host="$BKP_DB_HOST" \
  --port="$BKP_DB_PORT" \
  --user="$BKP_DB_USER" \
  --max-allowed-packet=64M \
  "$BKP_DB_NAME"

echo "Done."
