#!/usr/bin/env bash
# Backs up a real Postgres, MariaDB and MongoDB to a fake S3, and lets the restore test prove and disprove the backups.
#
#   tests/e2e.sh                                                builds the image from this checkout
#   RESTORE_TEST_IMAGE=ghcr.io/spalx/db-backup:1.8 tests/e2e.sh   uses a published one
set -uo pipefail
cd "$(dirname "$0")/.."

NET=restore-test-e2e
WORK=$(mktemp -d)
IMAGE="${RESTORE_TEST_IMAGE:-db-backup:restore-test-e2e}"
FAILED=0
SOURCES=(e2e-s3 e2e-postgres e2e-mariadb e2e-mongo)

pass() { echo "PASS  $1"; }
fail() {
  echo "FAIL  $1${2:+ -- $2}"
  FAILED=1
}
check() {
  local name="$1"
  shift
  if "$@" >/dev/null 2>&1; then pass "$name"; else fail "$name"; fi
}
cleanup() {
  docker rm -fv "${SOURCES[@]}" restore-test-db restore-test-restore >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

[ -n "${RESTORE_TEST_IMAGE:-}" ] || docker build -q -t "$IMAGE" .. >/dev/null || exit 1
docker network create "$NET" >/dev/null
docker run -d --name e2e-s3 --network "$NET" -e COM_ADOBE_TESTING_S3MOCK_STORE_INITIAL_BUCKETS=backups \
  adobe/s3mock:5.2.3 >/dev/null
docker run -d --name e2e-postgres --network "$NET" -e POSTGRES_USER=user -e POSTGRES_PASSWORD=pass \
  -e POSTGRES_DB=orders postgres:16-alpine >/dev/null
docker run -d --name e2e-mariadb --network "$NET" -e MARIADB_ROOT_PASSWORD=pass -e MARIADB_DATABASE=shop \
  mariadb:13.0.2 >/dev/null
docker run -d --name e2e-mongo --network "$NET" mongo:9.0.8 >/dev/null
for _ in $(seq 60); do
  docker exec e2e-postgres pg_isready -q -h 127.0.0.1 -U user -d orders &&
    docker exec e2e-mariadb healthcheck.sh --connect --innodb_initialized >/dev/null 2>&1 &&
    docker exec e2e-mongo mongosh --quiet --eval 'db.runCommand({ ping: 1 }).ok' >/dev/null 2>&1 && break
  sleep 1
done

docker exec e2e-postgres psql -q -U user -d orders -c \
  'create table orders (id int primary key, created_at timestamptz default now()); insert into orders select generate_series(1, 500)'
# The function belongs to root, so only an administrator can restore it.
docker exec e2e-mariadb mariadb -uroot -ppass shop -e \
  'create table sales (id int primary key, at datetime default current_timestamp); insert into sales (id) select seq from seq_1_to_500; create function twice(x int) returns int deterministic return x * 2'
docker exec e2e-mongo mongosh --quiet mongodb://127.0.0.1/app --eval \
  'db.visits.insertMany(Array.from({ length: 500 }, () => ({ at: new Date() })))' >/dev/null

mkdir -m 700 "$WORK/keys"
for key in good other; do
  docker run --rm --entrypoint age-keygen "$IMAGE" >"$WORK/keys/$key" 2>/dev/null
  chmod 600 "$WORK/keys/$key"
done
RECIPIENT=$(sed -n 's/^# public key: //p' "$WORK/keys/good")

export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test RESTORE_TEST_NETWORK="$NET"
aws_() {
  docker run --rm -i --network "$NET" -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION=us-east-1 \
    --entrypoint aws "$IMAGE" --endpoint-url http://e2e-s3:9090 "$@"
}
# back_up <type> <host> <port> <user> <database>
back_up() {
  docker run --rm --network "$NET" -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION=us-east-1 \
    -e BKP_DB_TYPE="$1" -e BKP_DB_HOST="$2" -e BKP_DB_PORT="$3" -e BKP_DB_USER="$4" -e BKP_DB_PASSWORD=pass \
    -e BKP_DB_NAME="$5" -e BKP_MONGO_URI="mongodb://$2:$3" -e BKP_S3_BUCKET=backups -e BKP_S3_PREFIX=alpha \
    -e BKP_S3_ENDPOINT=http://e2e-s3:9090 -e BKP_ENCRYPTION_RECIPIENT="$RECIPIENT" \
    --entrypoint /app/backup.sh "$IMAGE" >/dev/null 2>&1
}
back_up postgres e2e-postgres 5432 user orders
back_up mariadb e2e-mariadb 3306 root shop
back_up mongo e2e-mongo 27017 - app

# config [<key of the Postgres backup> [<SQL for its newest data>]]
config() {
  cat >"$WORK/config.toml" <<TOML
image = "$IMAGE"
keys_dir = "$WORK/keys"

[storage]
bucket = "backups"
endpoint = "http://e2e-s3:9090"
region = "us-east-1"

[[backups]]
folder = "alpha/orders"
type = "postgres"
image = "postgres:16-alpine"
key = "${1:-good}"
recent = "${2:-select extract(epoch from max(created_at)) from orders}"
recent_within = "1h"

[[backups]]
folder = "alpha/shop"
type = "mariadb"
image = "mariadb:13.0.2"
key = "good"
recent = "select unix_timestamp(max(at)) + twice(0) from sales"
recent_within = "1h"
server_args = ["--sql-mode=NO_ENGINE_SUBSTITUTION"]

[[backups]]
folder = "alpha/app"
type = "mongo"
image = "mongo:9.0.8"
key = "good"
recent = "db.visits.find().sort({ at: -1 }).limit(1).next().at.getTime() / 1000"
recent_within = "1h"
TOML
}
run() { python3 -m restore_test --config "$WORK/config.toml" "$@" >"$WORK/out" 2>&1; }
results() { aws_ s3 ls --recursive s3://backups/restore-test/ 2>/dev/null | awk '{print $4}' | sort | tr '\n' ' '; }
clean() { [ -z "$(docker ps -aq --filter name=restore-test-db --filter name=restore-test-restore)" ]; }

VOLUMES=$(docker volume ls -q | wc -l)

config other
run
RC=$?
if [ "$RC" = 1 ] && grep -q "FAILED alpha/orders" "$WORK/out" &&
  [ "$(results)" = "restore-test/alpha/app/last.json restore-test/alpha/shop/last.json " ]; then
  pass "a backup the key doesn't open fails, and the MariaDB and MongoDB backups after it pass and are recorded"
else
  fail "a backup the key doesn't open fails, and the MariaDB and MongoDB backups after it pass and are recorded" "rc=$RC $(results)"
  cat "$WORK/out"
fi

config good
run
RC=$?
if [ "$RC" = 0 ] && grep -q "passed alpha/orders" "$WORK/out" && ! grep -q "alpha/shop" "$WORK/out"; then
  pass "the next run tests only the one that failed, and it passes"
else
  fail "the next run tests only the one that failed, and it passes" "rc=$RC"
  cat "$WORK/out"
fi
check "its result names the file and its tables" \
  bash -c "docker run --rm --network $NET -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION=us-east-1 \
    --entrypoint aws $IMAGE --endpoint-url http://e2e-s3:9090 s3 cp s3://backups/restore-test/alpha/orders/last.json - |
    python3 -c 'import json, sys; r = json.load(sys.stdin); assert r[\"tables\"] == 1 and r[\"file\"].startswith(\"alpha/orders/\")'"

config good "select extract(epoch from max(created_at) - interval '5 days') from orders"
run alpha/orders
RC=$?
if [ "$RC" = 1 ] && grep -q "older than" "$WORK/out"; then pass "old data fails"; else
  fail "old data fails" "rc=$RC"
  cat "$WORK/out"
fi

config
echo "not a backup" | aws_ s3 cp - s3://backups/alpha/orders/2999-01-01_00-00-00.dump.age >/dev/null
run alpha/orders
RC=$?
if [ "$RC" = 1 ] && grep -q "FAILED alpha/orders" "$WORK/out"; then pass "a broken file fails"; else
  fail "a broken file fails" "rc=$RC"
  cat "$WORK/out"
fi

chmod 644 "$WORK/keys/good"
run alpha/shop
RC=$?
if [ "$RC" = 1 ] && grep -q "read by others" "$WORK/out"; then pass "a key others can read is refused"; else
  fail "a key others can read is refused" "rc=$RC"
fi

check "no container is left" clean
check "no volume is left" test "$(docker volume ls -q | wc -l)" = "$VOLUMES"

if [ "$FAILED" -ne 0 ]; then
  echo "restore-test e2e: FAILED"
  exit 1
fi
echo "restore-test e2e: all passed"
