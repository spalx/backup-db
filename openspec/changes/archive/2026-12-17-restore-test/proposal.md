## Why

A backup nobody has restored may not restore. Testing by hand happens once and is then forgotten. And `postgres-restore.sh`
can't be trusted in an emergency: into an empty database, which is the case after losing a server, or into Postgres 16, it
restores everything and then reports a failure.

## What Changes

- `restore-test/`: a program for a server of its own. Once a day it picks the backups not tested for 27 days. It restores
  each into a temporary database, checks that its tables and recent data are there, and deletes the database.
- Each success is stored in the bucket as a small file, so whatever watches the backups' age can watch the tests too. A
  test that keeps failing leaves its file to grow old.
- `postgres-restore.sh` succeeds when the data is restored, into an empty database and into a Postgres older than the
  image's tools. Any other error still fails it.

## Capabilities

### New Capabilities

- `restore-test`: how backups are test-restored, what is checked, and how a result is reported.
- `restore`: what a restore with the image's scripts reports.

### Modified Capabilities

None.

## Impact

- `postgres-restore.sh` and its test, a new image version, and the new `restore-test/` folder with its own tests.
- The test server needs the backups' private keys and a storage key that can read every backup. It should do nothing else
  and accept no connections but SSH.
