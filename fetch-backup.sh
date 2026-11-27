#!/usr/bin/env bash

source /app/encryption.sh

# Sets RESTORE_FILE. Call it as a plain statement: in a subshell the clean-up runs on return, and in a
# condition `set -e` stops applying.
fetch_backup() {
  local backup_file="$1" local_name="$2" identity tmp_dir="/tmp/bkp"

  # Read before anything else, so a missing key fails before the download and the restore
  if [[ "$backup_file" == *.age ]]; then
    identity=$(read_identity)
  fi

  mkdir -p "$tmp_dir"
  trap 'rm -rf /tmp/bkp' EXIT

  local s3_path="s3://${BKP_S3_BUCKET}/${BKP_S3_PREFIX}/${BKP_DB_NAME}/${backup_file}"

  echo "Downloading backup from:"
  echo "$s3_path"

  RESTORE_FILE="$tmp_dir/$local_name"

  if [[ "$backup_file" == *.age ]]; then
    aws s3 cp "$s3_path" "$RESTORE_FILE.age" \
      --endpoint-url "$BKP_S3_ENDPOINT"

    echo "Decrypting backup..."
    printf '%s\n' "$identity" | age -d -i - -o "$RESTORE_FILE" "$RESTORE_FILE.age"
    rm -f "$RESTORE_FILE.age"
  else
    aws s3 cp "$s3_path" "$RESTORE_FILE" \
      --endpoint-url "$BKP_S3_ENDPOINT"
  fi
}
