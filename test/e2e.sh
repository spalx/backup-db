#!/usr/bin/env bash
# Backs up a real Postgres, MariaDB and MongoDB to a fake S3 with the image, restores from it, and checks encryption.
#
#   test/e2e.sh                                              builds and tests this checkout
#   BKP_E2E_IMAGE=ghcr.io/spalx/db-backup:1.3 test/e2e.sh    tests a published image
set -uo pipefail

cd "$(dirname "$0")"

COMPOSE=(docker compose -f compose.yml)
FAILED=0

pass() { echo "PASS  $1"; }
fail() {
  echo "FAIL  $1${2:+ -- $2}"
  FAILED=1
}
check() {
  local name="$1"
  shift
  if "$@"; then pass "$name"; else fail "$name"; fi
}

cleanup() { "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1; }
trap cleanup EXIT

# sidecar [KEY=VALUE ...] -- <bash script>: runs the script in a one-off backup container, passing stdin through.
sidecar() {
  local envs=()
  while [ "$1" != "--" ]; do
    envs+=(-e "$1")
    shift
  done
  shift
  "${COMPOSE[@]}" run --rm -T --no-deps --quiet-pull "${envs[@]}" --entrypoint bash backup -c "$1" 2> >(grep -v -E '^ ?Container ' >&2)
}

# starts [KEY=VALUE ...]: starts the container with its own entrypoint and the schedule on.
# Prints "running" if it is still up after a few seconds, otherwise "exited:<code>".
starts() {
  local envs=(-e BKP_CRON_ENABLED=1) name="db-backup-e2e-start-$RANDOM"
  for e in "$@"; do envs+=(-e "$e"); done
  "${COMPOSE[@]}" run -d --no-deps --name "$name" "${envs[@]}" backup >/dev/null 2>&1
  sleep 4
  if [ "$(docker inspect -f '{{.State.Running}}' "$name")" = "true" ]; then
    echo running
  else
    echo "exited:$(docker inspect -f '{{.State.ExitCode}}' "$name")"
  fi
  docker logs "$name" >"$LAST_START_LOG" 2>&1
  docker rm -f "$name" >/dev/null
}

psql_app() { "${COMPOSE[@]}" exec -T db psql -U user -d app -tAc "$1"; }
rows() { psql_app "select count(*) from t" | tr -d '[:space:]'; }

MARIADB=(BKP_DB_TYPE=mariadb BKP_DB_HOST=mariadb BKP_DB_PORT=3306 BKP_DB_USER=user BKP_DB_PASSWORD=pass BKP_DB_NAME=app)
mariadb_app() { "${COMPOSE[@]}" exec -T mariadb mariadb -uuser -ppass -N app -e "$1"; }
mariadb_rows() { mariadb_app "select count(*) from t" | tr -d '[:space:]'; }

# The URI names no database, so a dump holds every database on the server.
MONGO=(BKP_DB_TYPE=mongo BKP_MONGO_URI=mongodb://mongo:27017 BKP_DB_NAME=app)
mongo_eval() { "${COMPOSE[@]}" exec -T mongo mongosh --quiet "mongodb://localhost:27017/$1" --eval "$2"; }
# mongo_state: "<app.a documents>/<app.a indexes>/<app.b documents>/<other.x documents>"
mongo_state() {
  local app other
  app=$(mongo_eval app 'const indexes = db.getCollectionNames().includes("a") ? db.a.getIndexes().length : 0;
    print(db.a.countDocuments() + "/" + indexes + "/" + db.b.countDocuments())')
  other=$(mongo_eval other 'print(db.x.countDocuments())')
  echo "$app/$other" | tr -d '[:space:]'
}

objects() {
  sidecar -- 'aws s3 ls "s3://$BKP_S3_BUCKET/$BKP_S3_PREFIX/$BKP_DB_NAME/" --endpoint-url "$BKP_S3_ENDPOINT" 2>/dev/null' |
    awk '{print $4}'
}
empty_bucket() {
  sidecar -- 'aws s3 rm "s3://$BKP_S3_BUCKET/$BKP_S3_PREFIX/" --recursive --endpoint-url "$BKP_S3_ENDPOINT" >/dev/null 2>&1; true'
}
object_head() {
  sidecar -- "aws s3 cp \"s3://\$BKP_S3_BUCKET/\$BKP_S3_PREFIX/\$BKP_DB_NAME/$1\" - --endpoint-url \"\$BKP_S3_ENDPOINT\" | head -c $2"
}

LAST_START_LOG=$(mktemp)
OUT=$(mktemp)

if [ -z "${BKP_E2E_IMAGE:-}" ]; then
  docker build -q -t db-backup:e2e .. >/dev/null || {
    echo "image build failed"
    exit 1
  }
fi

cleanup
"${COMPOSE[@]}" up -d --wait db db16 mariadb mongo s3 >/dev/null || {
  echo "test stack failed to start"
  exit 1
}

KEY=$(sidecar -- 'age-keygen 2>/dev/null')
RECIPIENT=$(awk '/^# public key:/ {print $4}' <<<"$KEY")
[ -n "$RECIPIENT" ] || {
  echo "could not generate an age key"
  exit 1
}

psql_app "create table t (id int primary key); insert into t select generate_series(1, 100)" >/dev/null
mariadb_app "create table t (id int primary key); insert into t select seq from seq_1_to_100" >/dev/null
mongo_eval app '
  db.a.insertMany(Array.from({ length: 200 }, (_, i) => ({ k: i })));
  db.a.createIndex({ k: 1 }, { unique: true });
  db.b.insertMany(Array.from({ length: 50 }, (_, i) => ({ n: i })));
  db.createCollection("empty");
  db.empty.createIndex({ e: 1 });
' >/dev/null
mongo_eval other 'db.x.insertOne({ n: 1 })' >/dev/null

# --- An encrypted backup -----------------------------------------------------------------

empty_bucket
sidecar "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" -- '/app/backup.sh' >"$OUT" 2>&1
ENCRYPTED=$(objects)
if [ "$(wc -l <<<"$ENCRYPTED" | tr -d ' ')" = 1 ] && [[ "$ENCRYPTED" == *.dump.age ]]; then
  pass "an encrypted backup uploads one .dump.age object"
else
  fail "an encrypted backup uploads one .dump.age object" "got: $(tr '\n' ' ' <<<"$ENCRYPTED")"
fi
check "the uploaded object is age ciphertext, not a dump" \
  test "$(object_head "$ENCRYPTED" 21)" = "age-encryption.org/v1"

# --- Restoring it -------------------------------------------------------------------------

psql_app "insert into t values (101)" >/dev/null
sidecar -- "/app/postgres-restore.sh $ENCRYPTED </dev/null" >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -qi "key" "$OUT" && [ "$(rows)" = 101 ]; then
  pass "a restore without the key fails, names the key and leaves the database alone"
else
  fail "a restore without the key fails, names the key and leaves the database alone" "rc=$RC rows=$(rows)"
fi

printf '%s\n' "$KEY" |
  sidecar -- "/app/postgres-restore.sh $ENCRYPTED && [ ! -e /tmp/bkp ] && echo NO_FILES_LEFT" >"$OUT" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && [ "$(rows)" = 100 ] && grep -q NO_FILES_LEFT "$OUT"; then
  pass "a restore with the key on stdin restores the backup and leaves no files"
else
  fail "a restore with the key on stdin restores the backup and leaves no files" "rc=$RC rows=$(rows)"
  tail -5 "$OUT"
fi

# --- What a Postgres restore reports --------------------------------------------------------

"${COMPOSE[@]}" exec -T db psql -q -U user -d postgres -c 'drop database app' -c 'create database app' >/dev/null
printf '%s\n' "$KEY" | sidecar -- "/app/postgres-restore.sh $ENCRYPTED" >"$OUT" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && [ "$(rows)" = 100 ]; then
  pass "a restore into an empty database succeeds"
else
  fail "a restore into an empty database succeeds" "rc=$RC rows=$(rows)"
  tail -5 "$OUT"
fi

rows16() { "${COMPOSE[@]}" exec -T db16 psql -U user -d app -tAc "select count(*) from t" | tr -d '[:space:]'; }
printf '%s\n' "$KEY" | sidecar BKP_DB_HOST=db16 -- "/app/postgres-restore.sh $ENCRYPTED" >"$OUT" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && [ "$(rows16)" = 100 ]; then
  pass "a restore into an older Postgres succeeds"
else
  fail "a restore into an older Postgres succeeds" "rc=$RC rows=$(rows16)"
  tail -5 "$OUT"
fi

# t can't be dropped while something the backup doesn't hold depends on it.
"${COMPOSE[@]}" exec -T db16 psql -q -U user -d app -c 'create view v as select * from t' >/dev/null
printf '%s\n' "$KEY" | sidecar BKP_DB_HOST=db16 -- "/app/postgres-restore.sh $ENCRYPTED" >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -q "depend" "$OUT"; then
  pass "a restore with a statement that fails reports a failure and shows it"
else
  fail "a restore with a statement that fails reports a failure and shows it" "rc=$RC"
  tail -5 "$OUT"
fi

# --- Failing closed -----------------------------------------------------------------------

check "the schedule refuses to start when encryption is required and the key is empty" \
  test "$(starts BKP_ENCRYPTION_REQUIRED=1 BKP_ENCRYPTION_RECIPIENT=)" != running
check "  ... and says which setting is missing" grep -q BKP_ENCRYPTION_RECIPIENT "$LAST_START_LOG"
check "the schedule refuses to start with a malformed key" \
  test "$(starts BKP_ENCRYPTION_RECIPIENT=age1notakey)" != running
check "the schedule starts when encryption is required and the key is valid" \
  test "$(starts BKP_ENCRYPTION_REQUIRED=1 "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT")" = running

empty_bucket
sidecar BKP_ENCRYPTION_REQUIRED=1 -- '/app/backup.sh' >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && [ -z "$(objects)" ]; then
  pass "a backup run that must encrypt and has no key fails and uploads nothing"
else
  fail "a backup run that must encrypt and has no key fails and uploads nothing" "rc=$RC objects=$(objects)"
fi

sidecar BKP_ENCRYPTION_RECIPIENT=age1notakey -- '/app/backup.sh' >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && [ -z "$(objects)" ]; then
  pass "a backup run with a malformed key fails and uploads nothing"
else
  fail "a backup run with a malformed key fails and uploads nothing" "rc=$RC objects=$(objects)"
fi

sidecar "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" BKP_S3_ENDPOINT=http://s3:1 BKP_RETRY_FIRST_WAIT=1 -- \
  '/app/backup.sh; rc=$?; [ ! -e /tmp/backup ] && echo NO_FILES_LEFT; exit $rc' >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -q NO_FILES_LEFT "$OUT"; then
  pass "a backup run whose upload fails leaves no dump in the container"
else
  fail "a backup run whose upload fails leaves no dump in the container" "rc=$RC"
fi
WAITS="$(grep -oE 'Retry [0-9] of 5 in [0-9]+s' "$OUT" | tr '\n' ',')"
if [ "$WAITS" = "Retry 1 of 5 in 1s,Retry 2 of 5 in 2s,Retry 3 of 5 in 4s,Retry 4 of 5 in 8s,Retry 5 of 5 in 16s," ]; then
  pass "a failing upload is retried 5 times, each wait twice the one before"
else
  fail "a failing upload is retried 5 times, each wait twice the one before" "got: $WAITS"
fi

sidecar BKP_RETRY_FIRST_WAIT=soon -- '/app/backup.sh' >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -q "BKP_RETRY_FIRST_WAIT must be a whole number" "$OUT"; then
  pass "a backup run with a malformed BKP_RETRY_FIRST_WAIT fails before it dumps"
else
  fail "a backup run with a malformed BKP_RETRY_FIRST_WAIT fails before it dumps" "rc=$RC"
fi

# --- Without encryption, as 1.2 -----------------------------------------------------------

check "the schedule starts with neither encryption setting" test "$(starts)" = running

empty_bucket
sidecar -- '/app/backup.sh' >"$OUT" 2>&1
PLAIN=$(objects)
if [ "$(wc -l <<<"$PLAIN" | tr -d ' ')" = 1 ] && [[ "$PLAIN" == *.dump ]] &&
  [ "$(object_head "$PLAIN" 5)" = PGDMP ]; then
  pass "without encryption settings, a backup uploads a plain .dump as 1.2 did"
else
  fail "without encryption settings, a backup uploads a plain .dump as 1.2 did" "got: $(tr '\n' ' ' <<<"$PLAIN")"
fi

psql_app "insert into t values (101)" >/dev/null
sidecar -- "/app/postgres-restore.sh $PLAIN </dev/null" >"$OUT" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && [ "$(rows)" = 100 ]; then
  pass "an unencrypted backup restores without a key"
else
  fail "an unencrypted backup restores without a key" "rc=$RC rows=$(rows)"
  tail -5 "$OUT"
fi

# --- MariaDB --------------------------------------------------------------------------------

empty_bucket
sidecar "${MARIADB[@]}" "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" -- '/app/backup.sh' >"$OUT" 2>&1
ENCRYPTED=$(objects)
if [ "$(wc -l <<<"$ENCRYPTED" | tr -d ' ')" = 1 ] && [[ "$ENCRYPTED" == *.sql.gz.age ]]; then
  pass "an encrypted MariaDB backup uploads one .sql.gz.age object"
else
  fail "an encrypted MariaDB backup uploads one .sql.gz.age object" "got: $(tr '\n' ' ' <<<"$ENCRYPTED")"
  tail -5 "$OUT"
fi
check "  ... which is age ciphertext, not a dump" \
  test "$(object_head "$ENCRYPTED" 21)" = "age-encryption.org/v1"

mariadb_app "insert into t values (101)" >/dev/null
sidecar "${MARIADB[@]}" -- "/app/mariadb-restore.sh $ENCRYPTED </dev/null" >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -qi "key" "$OUT" && [ "$(mariadb_rows)" = 101 ]; then
  pass "a MariaDB restore without the key fails, names the key and leaves the database alone"
else
  fail "a MariaDB restore without the key fails, names the key and leaves the database alone" "rc=$RC rows=$(mariadb_rows)"
fi

printf '%s\n' "$KEY" |
  sidecar "${MARIADB[@]}" -- "/app/mariadb-restore.sh $ENCRYPTED && [ ! -e /tmp/bkp ] && echo NO_FILES_LEFT" >"$OUT" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && [ "$(mariadb_rows)" = 100 ] && grep -q NO_FILES_LEFT "$OUT"; then
  pass "a MariaDB restore with the key on stdin restores the backup and leaves no files"
else
  fail "a MariaDB restore with the key on stdin restores the backup and leaves no files" "rc=$RC rows=$(mariadb_rows)"
  tail -5 "$OUT"
fi

sidecar "${MARIADB[@]}" "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" BKP_S3_ENDPOINT=http://s3:1 BKP_RETRY_FIRST_WAIT=1 -- \
  '/app/backup.sh; rc=$?; [ ! -e /tmp/backup ] && echo NO_FILES_LEFT; exit $rc' >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -q "Uploading backup" "$OUT" && grep -q NO_FILES_LEFT "$OUT"; then
  pass "a MariaDB backup run whose upload fails leaves no dump in the container"
else
  fail "a MariaDB backup run whose upload fails leaves no dump in the container" "rc=$RC"
fi

empty_bucket
sidecar "${MARIADB[@]}" -- '/app/backup.sh' >"$OUT" 2>&1
PLAIN=$(objects)
if [ "$(wc -l <<<"$PLAIN" | tr -d ' ')" = 1 ] && [[ "$PLAIN" == *.sql.gz ]] &&
  [ "$(object_head "$PLAIN" 2 | od -An -tx1 | tr -d ' \n')" = 1f8b ]; then
  pass "without encryption settings, a MariaDB backup uploads a gzip .sql.gz"
else
  fail "without encryption settings, a MariaDB backup uploads a gzip .sql.gz" "got: $(tr '\n' ' ' <<<"$PLAIN")"
  tail -5 "$OUT"
fi

mariadb_app "insert into t values (101)" >/dev/null
sidecar "${MARIADB[@]}" -- "/app/mariadb-restore.sh $PLAIN </dev/null" >"$OUT" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && [ "$(mariadb_rows)" = 100 ]; then
  pass "an unencrypted MariaDB backup restores without a key"
else
  fail "an unencrypted MariaDB backup restores without a key" "rc=$RC rows=$(mariadb_rows)"
  tail -5 "$OUT"
fi

# --- MongoDB --------------------------------------------------------------------------------

empty_bucket
sidecar "${MONGO[@]}" "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" -- '/app/backup.sh' >"$OUT" 2>&1
ENCRYPTED=$(objects)
if [ "$(wc -l <<<"$ENCRYPTED" | tr -d ' ')" = 1 ] && [[ "$ENCRYPTED" == *.gz.age ]]; then
  pass "an encrypted MongoDB backup uploads one .gz.age object"
else
  fail "an encrypted MongoDB backup uploads one .gz.age object" "got: $(tr '\n' ' ' <<<"$ENCRYPTED")"
  tail -5 "$OUT"
fi
check "  ... which is age ciphertext, not an archive" \
  test "$(object_head "$ENCRYPTED" 21)" = "age-encryption.org/v1"

# After the backup: app's collections are gone, and other gains a document the restore must not undo.
mongo_eval app 'db.a.drop(); db.b.drop(); db.empty.drop()' >/dev/null
mongo_eval other 'db.x.insertOne({ n: 2 })' >/dev/null
printf '%s\n' "$KEY" |
  sidecar "${MONGO[@]}" -- "/app/mongo-restore.sh $ENCRYPTED && [ ! -e /tmp/bkp ] && echo NO_FILES_LEFT" >"$OUT" 2>&1
RC=$?
STATE=$(mongo_state)
if [ "$RC" -eq 0 ] && [ "$STATE" = 200/2/50/2 ] && grep -q NO_FILES_LEFT "$OUT"; then
  pass "a MongoDB restore with no collection restores every collection of BKP_DB_NAME and no other database"
else
  fail "a MongoDB restore with no collection restores every collection of BKP_DB_NAME and no other database" \
    "rc=$RC a/indexes/b/other=$STATE, want 200/2/50/2"
  tail -5 "$OUT"
fi

# Its own starting point, whatever the restore above did: a differs from the backup, and b holds one document.
mongo_eval app 'db.a.insertOne({ k: 1000 }); db.b.deleteMany({}); db.b.insertOne({ n: 1000 })' >/dev/null
printf '%s\n' "$KEY" | sidecar "${MONGO[@]}" -- "/app/mongo-restore.sh $ENCRYPTED a" >"$OUT" 2>&1
RC=$?
STATE=$(mongo_state)
if [ "$RC" -eq 0 ] && [ "$STATE" = 200/2/1/2 ]; then
  pass "a MongoDB restore of one collection restores it and leaves the others as they are"
else
  fail "a MongoDB restore of one collection restores it and leaves the others as they are" \
    "rc=$RC a/indexes/b/other=$STATE, want 200/2/1/2"
  tail -5 "$OUT"
fi

empty_bucket
sidecar "${MONGO[@]}" -- '/app/backup.sh' >"$OUT" 2>&1
PLAIN=$(objects)
mongo_eval app 'db.a.deleteMany({}); db.a.insertOne({ k: 1000 }); db.b.drop()' >/dev/null
sidecar "${MONGO[@]}" -- "/app/mongo-restore.sh $PLAIN </dev/null" >"$OUT" 2>&1
RC=$?
STATE=$(mongo_state)
if [[ "$PLAIN" == *.gz ]] && [ "$RC" -eq 0 ] && [ "$STATE" = 200/2/1/2 ]; then
  pass "an unencrypted MongoDB backup restores whole without a key"
else
  fail "an unencrypted MongoDB backup restores whole without a key" "object=$PLAIN rc=$RC a/indexes/b/other=$STATE, want 200/2/1/2"
  tail -5 "$OUT"
fi

# The backup holds app.a, app.b and app.empty. Something to lose if a restore that matches nothing wrote anyway:
mongo_eval app 'db.a.insertOne({ k: 2000 })' >/dev/null
BEFORE=$(mongo_state)
sidecar "${MONGO[@]}" -- "/app/mongo-restore.sh $PLAIN ordrs </dev/null" >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -q "app.ordrs" "$OUT" && [ "$(mongo_state)" = "$BEFORE" ]; then
  pass "a MongoDB restore of a collection the backup doesn't hold fails, names it and writes nothing"
else
  fail "a MongoDB restore of a collection the backup doesn't hold fails, names it and writes nothing" \
    "rc=$RC state=$(mongo_state), was $BEFORE"
  tail -5 "$OUT"
fi

mongo_eval app 'db.empty.drop()' >/dev/null
sidecar "${MONGO[@]}" -- "/app/mongo-restore.sh $PLAIN empty </dev/null" >"$OUT" 2>&1
RC=$?
EMPTY=$(mongo_eval app 'print(db.getCollectionNames().includes("empty") ? db.empty.getIndexes().length : "missing")' | tr -d '[:space:]')
if [ "$RC" -eq 0 ] && [ "$EMPTY" = 2 ]; then
  pass "a MongoDB restore of an empty collection succeeds and recreates it with its index"
else
  fail "a MongoDB restore of an empty collection succeeds and recreates it with its index" "rc=$RC indexes=$EMPTY"
  tail -5 "$OUT"
fi

# The same archive under a database name it doesn't hold, as a sidecar with the wrong BKP_DB_NAME would see it
sidecar -- "aws s3 cp s3://\$BKP_S3_BUCKET/\$BKP_S3_PREFIX/app/$PLAIN s3://\$BKP_S3_BUCKET/\$BKP_S3_PREFIX/nope/$PLAIN \
  --endpoint-url \$BKP_S3_ENDPOINT >/dev/null"
BEFORE=$(mongo_state)
sidecar BKP_DB_TYPE=mongo BKP_MONGO_URI=mongodb://mongo:27017 BKP_DB_NAME=nope -- \
  "/app/mongo-restore.sh $PLAIN </dev/null" >"$OUT" 2>&1
RC=$?
NOPE=$(mongo_eval admin 'print(db.getMongo().getDBNames().includes("nope"))' | tr -d '[:space:]')
if [ "$RC" -ne 0 ] && grep -q "nope" "$OUT" && [ "$NOPE" = false ] && [ "$(mongo_state)" = "$BEFORE" ]; then
  pass "a MongoDB restore whose BKP_DB_NAME the backup doesn't hold fails and writes nothing"
else
  fail "a MongoDB restore whose BKP_DB_NAME the backup doesn't hold fails and writes nothing" \
    "rc=$RC nope-db=$NOPE state=$(mongo_state), was $BEFORE"
  tail -5 "$OUT"
fi

rm -f "$LAST_START_LOG" "$OUT"

if [ "$FAILED" -ne 0 ]; then
  echo "e2e: FAILED"
  exit 1
fi
echo "e2e: all passed"
