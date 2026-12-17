import secrets
import time
from abc import ABC, abstractmethod

from restore_test.config import Backup, Config
from restore_test.docker import DockerError, docker
from restore_test.storage import CREDENTIALS

CONTAINER = "restore-test-db"
_RESTORE_CONTAINER = "restore-test-restore"
_START_SECONDS = 180
_RESTORE_SECONDS = 6 * 3600
_QUERY_SECONDS = 1800


# A temporary database in a container that publishes no port. Its data is in the image's own anonymous volume.
class TemporaryDatabase(ABC):
    port: int
    user = ""

    def __init__(self, backup: Backup, config: Config, network: str):
        self._backup = backup
        self._config = config
        self._network = network
        self._password = secrets.token_hex(16)

    @abstractmethod
    def _settings(self) -> dict[str, str]: ...

    # Nothing here outlives the test, so the server may skip what protects its data in a crash.
    @abstractmethod
    def _fast(self) -> list[str]: ...

    @abstractmethod
    def _client(self, text: str) -> list[str]: ...

    @abstractmethod
    def count_tables(self) -> int: ...

    def _ready(self) -> list[str]:
        return self._client("select 1")

    def _connection(self) -> dict[str, str]:
        return {
            "BKP_DB_HOST": CONTAINER,
            "BKP_DB_PORT": str(self.port),
            "BKP_DB_USER": self.user,
            "BKP_DB_PASSWORD": self._password,
        }

    def start(self) -> None:
        self.remove()
        settings = [part for name, value in self._settings().items() for part in ("-e", f"{name}={value}")]
        docker(
            "run", "-d", "--name", CONTAINER, "--network", self._network, *settings,
            self._backup.image, *self._fast(), *self._backup.server_args, timeout=1800,
        )  # fmt: skip
        deadline = time.monotonic() + _START_SECONDS
        while True:
            try:
                docker("exec", CONTAINER, *self._ready())
                return
            except DockerError as error:
                if time.monotonic() > deadline:
                    raise DockerError(f"the temporary database didn't start: {error}") from None
                time.sleep(2)

    def restore(self, name: str, identity: str) -> None:
        settings = {
            "BKP_DB_TYPE": self._backup.type,
            "BKP_DB_NAME": self._backup.database,
            "BKP_S3_BUCKET": self._config.bucket,
            "BKP_S3_PREFIX": self._backup.prefix,
            "BKP_S3_ENDPOINT": self._config.endpoint,
            "AWS_DEFAULT_REGION": self._config.region,
            "AWS_EC2_METADATA_DISABLED": "true",
            **self._connection(),
        }
        docker(
            "run", "--rm", "-i", "--name", _RESTORE_CONTAINER, "--network", self._network, *CREDENTIALS,
            *[part for name_, value in settings.items() for part in ("-e", f"{name_}={value}")],
            "--entrypoint", f"/app/{self._backup.type}-restore.sh", self._config.image, name,
            stdin=identity, timeout=_RESTORE_SECONDS,
        )  # fmt: skip

    def query(self, text: str) -> str:
        return docker("exec", CONTAINER, *self._client(text), timeout=_QUERY_SECONDS)

    # A restore that took too long is still running.
    def remove(self) -> None:
        for container in (_RESTORE_CONTAINER, CONTAINER):
            try:
                docker("rm", "--force", "--volumes", container)
            except DockerError as error:
                if "No such container" not in str(error):
                    raise


class Postgres(TemporaryDatabase):
    port = 5432
    user = "postgres"

    def _settings(self) -> dict[str, str]:
        return {"POSTGRES_PASSWORD": self._password, "POSTGRES_DB": self._backup.database}

    def _fast(self) -> list[str]:
        options = ("fsync=off", "full_page_writes=off", "wal_level=minimal", "max_wal_senders=0")
        return ["postgres", *[part for option in options for part in ("-c", option)]]

    # Over TCP: while it initialises, Postgres listens on its socket only.
    def _client(self, text: str) -> list[str]:
        url = f"postgresql://{self.user}:{self._password}@127.0.0.1/{self._backup.database}"
        return ["psql", "-v", "ON_ERROR_STOP=1", "-At", "-d", url, "-c", text]

    def count_tables(self) -> int:
        return int(
            self.query(
                "select count(*) from information_schema.tables where table_type = 'BASE TABLE' "
                "and table_schema not in ('pg_catalog', 'information_schema')"
            )
        )


class MariaDb(TemporaryDatabase):
    port = 3306
    # Functions and views that belong to another user can only be restored by an administrator.
    user = "root"

    def _settings(self) -> dict[str, str]:
        return {"MARIADB_ROOT_PASSWORD": self._password, "MARIADB_DATABASE": self._backup.database}

    def _fast(self) -> list[str]:
        return ["--innodb-flush-log-at-trx-commit=0", "--innodb-doublewrite=0", "--innodb-buffer-pool-size=1G"]

    def _client(self, text: str) -> list[str]:
        login = ["-h127.0.0.1", f"-u{self.user}", f"-p{self._password}", "--skip-ssl-verify-server-cert"]
        return ["mariadb", *login, "-N", "-B", "-e", text, self._backup.database]

    def count_tables(self) -> int:
        return int(
            self.query(
                "select count(*) from information_schema.tables "
                "where table_type = 'BASE TABLE' and table_schema = database()"
            )
        )


class Mongo(TemporaryDatabase):
    port = 27017

    def _settings(self) -> dict[str, str]:
        return {}

    def _fast(self) -> list[str]:
        return ["mongod", "--bind_ip_all", "--wiredTigerCacheSizeGB", "1"]

    def _client(self, text: str) -> list[str]:
        return ["mongosh", "--quiet", f"mongodb://127.0.0.1/{self._backup.database}", "--eval", f"print({text})"]

    def _ready(self) -> list[str]:
        return self._client("db.runCommand({ ping: 1 }).ok")

    def _connection(self) -> dict[str, str]:
        return {"BKP_MONGO_URI": f"mongodb://{CONTAINER}:{self.port}"}

    def count_tables(self) -> int:
        return int(self.query("db.getCollectionNames().length"))


_OF_TYPE = {"postgres": Postgres, "mariadb": MariaDb, "mongo": Mongo}


def temporary_database(backup: Backup, config: Config, network: str) -> TemporaryDatabase:
    return _OF_TYPE[backup.type](backup, config, network)
