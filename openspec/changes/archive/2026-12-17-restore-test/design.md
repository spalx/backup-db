## Context

The image has the client tools, the decryption and the restore scripts. Its private key comes on standard input and is
never stored. A test every month without a person needs a machine that holds the keys.

## Decisions

- **A server of its own.** The keys open every backup, so they stay off the servers that make backups and off any that
  accept connections from outside.
- **A host program that starts containers**, not a container given Docker's socket, which would be root on the host
  anyway. It is Python's standard library only, so the server needs nothing but Docker.
- **It restores with the image's own scripts**, the ones used in an emergency, so the test also tests them.
- **Each backup is restored into the database version production runs**, one at a time, so the disk holds only the largest.
- **Due daily, tested monthly.** A failed test is tried again the next day. A passing problem, such as storage not
  answering, then raises no alert, and a real one is never left for a month.
- **The result is a file in the bucket**, replaced by each success. The test server then needs no way into the monitoring,
  and a server that died looks the same as a failed test: the file grows old.
- **Recent data is a query per backup that returns Unix seconds**, compared with the time of the backup, not with now. A
  backup with no such data says why, so it can't be forgotten.

## Risks / Trade-offs

- [The storage key can write its results] → only under the results' folder; it can't change or delete a backup.
- [A database outgrows the disk] → its test fails and alerts.
