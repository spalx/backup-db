#!/usr/bin/env bash
set -euo pipefail

TIMESTAMP=$(date +"%Y-%m-%d_%H-%M-%S")
BACKUP_DIR="/tmp/backup"

source /app/encryption.sh

mkdir -p "$BACKUP_DIR"
trap 'rm -rf "$BACKUP_DIR"' EXIT

log() {
  echo "[$(date)] $1"
}

# Retries a failing command up to 5 times, waiting BKP_RETRY_FIRST_WAIT seconds (30 by default) before the first retry
# and twice as long before each next one: about 15 minutes in all, so a network blip or a storage outage of a few
# minutes doesn't cost a whole run.
RETRY_FIRST_WAIT="${BKP_RETRY_FIRST_WAIT:-30}"
if ! [[ "$RETRY_FIRST_WAIT" =~ ^[0-9]+$ ]]; then
  log "BKP_RETRY_FIRST_WAIT must be a whole number of seconds"
  exit 1
fi

retry() {
  local n=0 wait="$RETRY_FIRST_WAIT"
  until "$@"; do
    n=$((n+1))
    if [ "$n" -gt 5 ]; then
      log "Command failed after retries"
      exit 1
    fi
    log "Retry $n of 5 in ${wait}s..."
    sleep "$wait"
    wait=$((wait*2))
  done
}

check_encryption || exit 1

log "Starting $BKP_DB_TYPE backup"

if [ "$BKP_DB_TYPE" = "postgres" ]; then

  FILE="$BACKUP_DIR/${BKP_DB_NAME}_${TIMESTAMP}.dump"
  EXTENSION="dump"

  export PGPASSWORD="$BKP_DB_PASSWORD"

  retry pg_dump \
    -h "$BKP_DB_HOST" \
    -p "$BKP_DB_PORT" \
    -U "$BKP_DB_USER" \
    -d "$BKP_DB_NAME" \
    -Fc \
    -Z 9 \
    -f "$FILE"

elif [ "$BKP_DB_TYPE" = "mongo" ]; then

  FILE="$BACKUP_DIR/${BKP_DB_NAME}_${TIMESTAMP}.gz"
  EXTENSION="gz"

  if [ -n "${BKP_MONGO_URI:-}" ]; then

    retry mongodump \
      --uri="$BKP_MONGO_URI" \
      --archive="$FILE" \
      --gzip

  else

    retry mongodump \
      --host "$BKP_DB_HOST" \
      --port "$BKP_DB_PORT" \
      --username "$BKP_DB_USER" \
      --password "$BKP_DB_PASSWORD" \
      --db "$BKP_DB_NAME" \
      --archive="$FILE" \
      --gzip

  fi

elif [ "$BKP_DB_TYPE" = "mariadb" ]; then

  FILE="$BACKUP_DIR/${BKP_DB_NAME}_${TIMESTAMP}.sql"
  EXTENSION="sql.gz"

  export MYSQL_PWD="$BKP_DB_PASSWORD"

  # One consistent snapshot without locking the tables; --no-tablespaces needs no PROCESS privilege
  retry mariadb-dump \
    --host="$BKP_DB_HOST" \
    --port="$BKP_DB_PORT" \
    --user="$BKP_DB_USER" \
    --single-transaction \
    --quick \
    --routines \
    --triggers \
    --no-tablespaces \
    --default-character-set=utf8mb4 \
    --max-allowed-packet=64M \
    --result-file="$FILE" \
    "$BKP_DB_NAME"

  gzip -9 "$FILE"
  FILE="$FILE.gz"

else
  log "Unsupported BKP_DB_TYPE"
  exit 1
fi

if [ -n "${BKP_ENCRYPTION_RECIPIENT:-}" ]; then

  log "Encrypting backup"

  age -r "$BKP_ENCRYPTION_RECIPIENT" -o "$FILE.age" "$FILE"
  rm -f "$FILE"

  FILE="$FILE.age"
  EXTENSION="$EXTENSION.age"

fi

S3_PATH="s3://${BKP_S3_BUCKET}/${BKP_S3_PREFIX}/${BKP_DB_NAME}/${TIMESTAMP}.${EXTENSION}"

log "Uploading backup"

retry aws s3 cp "$FILE" "$S3_PATH" \
  --endpoint-url "$BKP_S3_ENDPOINT" \
  --no-progress

log "Upload complete"

rm -rf "$BACKUP_DIR"

# -----------------------
# RETENTION CLEANUP
# -----------------------

if [ -n "${BKP_RETENTION_DAYS:-}" ]; then

  log "Running retention cleanup (>${BKP_RETENTION_DAYS} days)"

  aws s3 ls "s3://${BKP_S3_BUCKET}/${BKP_S3_PREFIX}/${BKP_DB_NAME}/" \
    --endpoint-url "$BKP_S3_ENDPOINT" \
  | while read -r line; do

      createDate=$(echo $line | awk '{print $1" "$2}')
      fileName=$(echo $line | awk '{print $4}')

      if [[ -n "$fileName" ]]; then

        createDate=$(date -d "$createDate" +%s)
        olderThan=$(date -d "$BKP_RETENTION_DAYS days ago" +%s)

        if [[ $createDate -lt $olderThan ]]; then

          log "Deleting old backup: $fileName"

          aws s3 rm "s3://${BKP_S3_BUCKET}/${BKP_S3_PREFIX}/${BKP_DB_NAME}/$fileName" \
            --endpoint-url "$BKP_S3_ENDPOINT"

        fi
      fi
  done
fi

log "Backup job completed"
