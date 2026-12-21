### Sidecar service for backing up Mongo, Postgres and MariaDB databases

`BKP_DB_TYPE` is `postgres`, `mongo` or `mariadb`. A MariaDB (or MySQL) backup is a gzip SQL dump, uploaded as
`<prefix>/<db>/<timestamp>.sql.gz`, or `.sql.gz.age` when encrypted. Restore one with
`docker exec -i <container> /app/mariadb-restore.sh <file> < key.txt`. The settings are in `.env.example`.

A Mongo restore, `/app/mongo-restore.sh <file> [collection]`, restores every collection of `BKP_DB_NAME` when no
collection is given, and only that collection when one is. Neither touches another database in the dump.
A Mongo restore whose collection, or `BKP_DB_NAME`, matches nothing in the backup fails before it writes anything.

A dump or upload that fails is retried 5 times, waiting `BKP_RETRY_FIRST_WAIT` seconds (30 by default) before the
first retry and twice as long before each next one, about 15 minutes in all. A run that still fails exits non-zero, and
the backup monitor reports the missing backup.

A Postgres restore succeeds into an empty database and into a Postgres older than the image's client tools, whose one
unknown setting (`transaction_timeout`) it reports and ignores. Any other error fails it.

### Testing that backups restore

[`restore-test/`](restore-test) restores each backup once a month into a temporary database, checks that its tables and
recent data are there, and deletes the database. It runs on a server of its own, because it holds the private keys: let
that server do nothing else and accept only SSH. It needs Docker, Python 3.11 or later, and disk for the largest database.

1. Check this repository out to `/opt/backup-db`.
2. Copy `restore-test/config.toml.example` to `/etc/restore-test/config.toml` and list the backups.
3. Put a storage key in `/etc/restore-test/storage.env` (mode 600) that can list and read the backups and write only
   under the results' folder.
4. Put each private key in a file of its own in `/etc/restore-test/keys` (mode 600).
5. Copy both files from `restore-test/systemd/` to `/etc/systemd/system/`, then run
   `systemctl enable --now restore-test.timer`.

The timer runs every night and tests what is due: a backup whose last success is 27 days old. Start it by hand with
`systemctl start restore-test`, and read it with `journalctl -u restore-test`. To test some backups now, due or not, run
`python3 -m restore_test <folder> ...` in `restore-test/` with the variables of `storage.env`.

Each success replaces `restore-test/<backup's folder>/last.json` in the bucket. A failed test leaves the old one, so watch
the age of these files: one older than about a month means that backup has stopped proving itself, or the server has.

Tests: `python3 -m unittest discover -s tests -t .` and `tests/e2e.sh`, both in `restore-test/`.
