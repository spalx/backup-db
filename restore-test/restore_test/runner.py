import json
from collections.abc import Callable, Iterable
from datetime import UTC, datetime
from pathlib import Path
from typing import Protocol

from restore_test.config import Backup, Config
from restore_test.storage import StoredFile


class TestFailed(Exception):
    pass


class Storage(Protocol):
    def newest(self, folder: str) -> StoredFile | None: ...
    def result_time(self, key: str) -> datetime | None: ...
    def write(self, key: str, text: str) -> None: ...


class Database(Protocol):
    def start(self) -> None: ...
    def restore(self, name: str, identity: str) -> None: ...
    def count_tables(self) -> int: ...
    def query(self, text: str) -> str: ...
    def remove(self) -> None: ...


def read_identity(path: Path) -> str:
    if not path.is_file():
        raise TestFailed(f"no private key in {path}")
    if path.stat().st_mode & 0o077:
        raise TestFailed(f"{path} can be read by others; run chmod 600 on it")
    return path.read_text()


class Runner:
    def __init__(
        self,
        config: Config,
        storage: Storage,
        database_of: Callable[[Backup], Database],
        now: Callable[[], datetime],
        log: Callable[[str], object],
    ):
        self._config = config
        self._storage = storage
        self._database_of = database_of
        self._now = now
        self._log = log

    # Tests the named backups, or every one that is due. Returns the folders whose test failed.
    def run(self, folders: Iterable[str] = ()) -> list[str]:
        named = list(folders)
        if unknown := set(named) - {backup.folder for backup in self._config.backups}:
            raise ValueError(f"not configured: {', '.join(sorted(unknown))}")
        failed = []
        for backup in self._config.backups:
            if named and backup.folder not in named:
                continue
            # One broken backup, whatever breaks, must not keep the others from being tested.
            try:
                if named or self._is_due(backup):
                    self._test(backup)
            except Exception as error:  # noqa: BLE001
                self._log(f"FAILED {backup.folder}: {error}")
                failed.append(backup.folder)
        return failed

    def _result_key(self, backup: Backup) -> str:
        return f"{self._config.results}/{backup.folder}/last.json"

    def _is_due(self, backup: Backup) -> bool:
        tested = self._storage.result_time(self._result_key(backup))
        return tested is None or self._now() - tested >= self._config.every

    def _test(self, backup: Backup) -> None:
        identity = read_identity(self._config.keys_dir / backup.key)
        file = self._storage.newest(backup.folder)
        if file is None:
            raise TestFailed("the folder holds no file")
        self._log(f"testing {backup.folder}/{file.name} in {backup.image}")
        database = self._database_of(backup)
        try:
            database.start()
            started = self._now()
            database.restore(file.name, identity)
            seconds = round((self._now() - started).total_seconds())
            tables = database.count_tables()
            if tables == 0:
                raise TestFailed("the restored database has no tables")
            newest = self._newest_data(backup, database, file)
        finally:
            database.remove()
        result = {
            "file": f"{backup.folder}/{file.name}",
            "tested_at": self._now().isoformat(),
            "restore_seconds": seconds,
            "tables": tables,
            "newest_data": newest.isoformat() if newest else None,
        }
        self._storage.write(self._result_key(backup), json.dumps(result, indent=2) + "\n")
        self._log(f"passed {backup.folder}: {tables} tables in {seconds}s, newest data {newest or 'not checked'}")

    def _newest_data(self, backup: Backup, database: Database, file: StoredFile) -> datetime | None:
        if backup.recent is None or backup.recent_within is None:
            return None
        answer = database.query(backup.recent).strip()
        if not answer or answer.upper() == "NULL":
            raise TestFailed("the restored database has no newest data")
        try:
            newest = datetime.fromtimestamp(float(answer), UTC)
        except ValueError:
            raise TestFailed(f"recent must return Unix seconds, not {answer[:80]!r}") from None
        if file.made_at - newest > backup.recent_within:
            raise TestFailed(
                f"its newest data is from {newest:%Y-%m-%d %H:%M} UTC, older than {backup.recent_within} before the "
                f"backup of {file.made_at:%Y-%m-%d %H:%M} UTC"
            )
        return newest
