import re
import tomllib
from dataclasses import dataclass
from datetime import timedelta
from pathlib import Path

DATABASE_TYPES = ("postgres", "mariadb", "mongo")
_UNITS = {"m": "minutes", "h": "hours", "d": "days"}
_TOP_LEVEL = {"storage", "backups", "every", "results", "keys_dir", "image"}
_STORAGE = {"bucket", "endpoint", "region"}
_BACKUP = {"folder", "type", "image", "key", "recent", "recent_within", "no_recent", "server_args"}


class ConfigError(ValueError):
    pass


@dataclass(frozen=True)
class Backup:
    # The folder of a backup is <prefix>/<database>, as the backup sidecar uploads it.
    prefix: str
    database: str
    type: str
    image: str
    # The name of the private key's file in keys_dir.
    key: str
    # Returns the newest data's time in Unix seconds; None for a database configured without one.
    recent: str | None
    recent_within: timedelta | None
    server_args: tuple[str, ...]

    @property
    def folder(self) -> str:
        return f"{self.prefix}/{self.database}"


@dataclass(frozen=True)
class Config:
    bucket: str
    endpoint: str
    region: str
    every: timedelta
    results: str
    keys_dir: Path
    image: str
    backups: list[Backup]


def _duration(text: str) -> timedelta:
    match = re.fullmatch(r"(\d+)([mhd])", str(text))
    if not match:
        raise ConfigError(f"not a duration such as 12h or 2d: {text!r}")
    return timedelta(**{_UNITS[match.group(2)]: int(match.group(1))})


def _check(raw: dict, allowed: set[str], required: set[str], where: str) -> None:
    if unknown := sorted(set(raw) - allowed):
        raise ConfigError(f"unknown setting in {where}: {', '.join(unknown)}")
    if missing := sorted(name for name in required if not raw.get(name)):
        raise ConfigError(f"missing in {where}: {', '.join(missing)}")


def _backup(raw: dict) -> Backup:
    folder = str(raw.get("folder", ""))
    _check(raw, _BACKUP, {"folder", "type", "image", "key"}, f"backup {folder}")
    prefix, _, database = folder.rpartition("/")
    if not prefix or not database:
        raise ConfigError(f"not a folder as <prefix>/<database>: {folder!r}")
    if raw["type"] not in DATABASE_TYPES:
        raise ConfigError(f"{folder}: unknown type {raw['type']!r}, not one of {', '.join(DATABASE_TYPES)}")
    if not re.fullmatch(r"[A-Za-z0-9_-]+", raw["key"]):
        raise ConfigError(f"{folder}: key is the name of a file in keys_dir, not {raw['key']!r}")
    if bool(raw.get("recent")) == bool(raw.get("no_recent")):
        raise ConfigError(f"{folder}: needs either recent, a query for its newest data, or no_recent, why it has none")
    if raw.get("recent") and not raw.get("recent_within"):
        raise ConfigError(f"{folder}: recent needs recent_within, how old the newest data may be")
    return Backup(
        prefix=prefix,
        database=database,
        type=raw["type"],
        image=raw["image"],
        key=raw["key"],
        recent=raw.get("recent"),
        recent_within=_duration(raw["recent_within"]) if raw.get("recent") else None,
        server_args=tuple(raw.get("server_args", ())),
    )


def load_config(path: Path) -> Config:
    raw = tomllib.loads(Path(path).read_text())
    _check(raw, _TOP_LEVEL, {"storage", "backups"}, str(path))
    storage = raw["storage"]
    _check(storage, _STORAGE, _STORAGE, "storage")
    backups = [_backup(entry) for entry in raw["backups"]]
    folders = [backup.folder for backup in backups]
    if twice := sorted({folder for folder in folders if folders.count(folder) > 1}):
        raise ConfigError(f"configured twice: {', '.join(twice)}")
    return Config(
        **storage,
        every=_duration(raw.get("every", "27d")),
        results=raw.get("results", "restore-test"),
        keys_dir=Path(raw.get("keys_dir", "/etc/restore-test/keys")),
        image=raw.get("image", "ghcr.io/spalx/db-backup:1.8"),
        backups=backups,
    )
