# restore-test Specification

## Purpose
Proves every month, without a person, that each backup restores and holds recent data.

## Requirements

### Requirement: Every configured backup is test-restored every month
Once a day the restore test SHALL pick every configured backup with no successful test in the last 27 days, or the
configured period. It SHALL restore the newest file of each, one at a time, into a new temporary database of the
configured image, with the image's own restore scripts. The temporary database SHALL be deleted afterwards, whether the
test passed or failed. One failed test SHALL not stop the others.

#### Scenario: A backup that is due
- **WHEN** the last successful test of `alpha/orders` is 28 days old and the daily run starts
- **THEN** its newest file is restored into a temporary database, and no container or volume is left afterwards

#### Scenario: A backup tested recently
- **WHEN** the last successful test of `alpha/orders` is 10 days old
- **THEN** the daily run doesn't test it

#### Scenario: One backup is broken
- **WHEN** the first of two due backups can't be decrypted
- **THEN** the second is still tested, and the run ends with a failure naming the first

### Requirement: A test passes only when the data is there
A test SHALL fail when the folder holds no file, the restore fails, or the restored database has no tables. The
configuration SHALL give each backup a query for its newest data, or the reason it has none. The test SHALL also fail when
the query returns nothing, or data older than its allowed age before the backup was made.

#### Scenario: Old data
- **WHEN** the newest order in a backup made today is 10 days old, and 2 days are allowed
- **THEN** the test fails and names both times

#### Scenario: A quiet database
- **WHEN** a backup is configured with the reason it has no recent data
- **THEN** it passes once its tables are restored

### Requirement: A success is recorded in the bucket
A passed test SHALL replace `<results folder>/<backup's folder>/last.json` in the bucket with the file tested, the time,
how long the restore took and what was found. A failed test SHALL write nothing there, so that the file's age shows how
long ago the backup was last proven.

#### Scenario: A failure after a success
- **WHEN** a test fails for a backup that passed last month
- **THEN** its `last.json` still has last month's time

### Requirement: Private keys are never exposed
A private key SHALL be read from a file only its owner can read, and passed to the restore on standard input. A key file
others can read SHALL be refused. No key SHALL appear in a command line, a container's settings or the logs.

#### Scenario: A key file others can read
- **WHEN** a key's file has mode 644
- **THEN** the tests of its backups fail, naming the file, and nothing is downloaded
