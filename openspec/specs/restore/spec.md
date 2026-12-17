# restore Specification

## Purpose
What the image's restore scripts report, so that a success means the data is there and a failure means it isn't.

## Requirements

### Requirement: A Postgres restore succeeds when the data is restored
`postgres-restore.sh` SHALL exit with success when every statement of the backup was applied, whether the database was
empty or not. It SHALL also succeed when the only statement refused is the `transaction_timeout` setting, which a Postgres
older than the image's tools doesn't know. Any other refused statement SHALL make it exit with a failure that shows the
error.

#### Scenario: An empty database
- **WHEN** a backup is restored into a new, empty database
- **THEN** the data is there and the script exits with success

#### Scenario: An older Postgres
- **WHEN** a backup of a Postgres 16 database is restored into Postgres 16
- **THEN** the data is there and the script exits with success

#### Scenario: A statement that fails
- **WHEN** a table can't be created during a restore
- **THEN** the script exits with a failure and shows the error
