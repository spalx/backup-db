## 1. The Postgres restore

- [x] 1.1 Test first: a restore into an empty database, into Postgres 16, and one with a statement that fails
- [x] 1.2 `postgres-restore.sh`

## 2. The restore test

- [x] 2.1 Test first: the configuration, which backups are due, the checks, the result and the key file's mode
- [x] 2.2 The program, its configuration example and its systemd units
- [x] 2.3 End to end, with Postgres, MariaDB and MongoDB, a fake S3 and throwaway keys: passes, a broken file, old data, a
  wrong key, and nothing left behind
- [x] 2.4 The README explains both

## 3. Check

- [x] 3.1 The same end-to-end run on the server it is for
