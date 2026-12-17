import argparse
import fcntl
import os
import sys
from datetime import UTC, datetime
from functools import partial
from pathlib import Path

from restore_test.config import ConfigError, load_config
from restore_test.databases import temporary_database
from restore_test.docker import DockerError, docker
from restore_test.runner import Runner
from restore_test.storage import Storage


def main() -> int:
    parser = argparse.ArgumentParser(
        prog="restore-test", description="Restores each backup that is due into a temporary database and checks it."
    )
    parser.add_argument("folders", nargs="*", help="test these now, due or not")
    parser.add_argument("--config", type=Path, default=Path("/etc/restore-test/config.toml"))
    args = parser.parse_args()
    log = partial(print, flush=True)

    try:
        config = load_config(args.config)
    except (ConfigError, OSError) as error:
        log(f"{args.config}: {error}")
        return 2
    if missing := [name for name in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY") if not os.environ.get(name)]:
        log(f"not set: {', '.join(missing)}")
        return 2

    # The daily run and one started by hand would share the temporary database's name.
    with open(args.config) as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            log("another run is in progress")
            return 2
        network = os.environ.get("RESTORE_TEST_NETWORK", "restore-test")
        try:
            docker("network", "inspect", network)
        except DockerError:
            docker("network", "create", network)
        storage = Storage(config.image, config.bucket, config.endpoint, config.region, network)
        runner = Runner(
            config,
            storage,
            lambda backup: temporary_database(backup, config, network),
            lambda: datetime.now(UTC),
            log,
        )
        try:
            failed = runner.run(args.folders)
        except ValueError as error:
            log(str(error))
            return 2
    log(f"{len(failed)} failed: {', '.join(failed)}" if failed else "nothing failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
