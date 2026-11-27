#!/usr/bin/env bash
# Sourced by the restore scripts.

source /app/encryption.sh

# fetch_backup <backup-file> <local-name>: downloads the backup into /tmp/bkp, decrypting a .age one with
# the private key read from stdin, and sets RESTORE_FILE to the local file. /tmp/bkp is removed when the
# calling script exits.
#
# Call it as a plain statement, never in a command substitution, `if`, `&&` or `||`: a subshell would run
# the clean-up as soon as the function returned, and a condition turns off `set -e` inside the function.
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
