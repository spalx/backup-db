### Sidecar service for backing up Mongo, Postgres and MariaDB databases

`BKP_DB_TYPE` is `postgres`, `mongo` or `mariadb`. A MariaDB (or MySQL) backup is a gzip SQL dump, uploaded as
`<prefix>/<db>/<timestamp>.sql.gz`, or `.sql.gz.age` when encrypted. Restore one with
`docker exec -i <container> /app/mariadb-restore.sh <file> < key.txt`. The settings are in `.env.example`.
