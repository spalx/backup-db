import json
import os
import tempfile
import unittest
from datetime import UTC, datetime, timedelta
from pathlib import Path

from restore_test.config import Backup, Config
from restore_test.runner import Runner, TestFailed
from restore_test.storage import StoredFile

NOW = datetime(2026, 12, 18, 3, 0, tzinfo=UTC)
MADE = NOW - timedelta(hours=3)


def backup(folder="alpha/orders", **changes):
    prefix, database = folder.rsplit("/", 1)
    values = {
        "prefix": prefix, "database": database, "type": "postgres", "image": "postgres:18", "key": "alpha",
        "recent": "select 1", "recent_within": timedelta(days=2), "server_args": (),
    }  # fmt: skip
    return Backup(**(values | changes))


class FakeStorage:
    def __init__(self, newest=None, results=None):
        self.files = newest if newest is not None else {"alpha/orders": StoredFile("1.dump.age", MADE)}
        self.tested = results or {}
        self.written = {}

    def newest(self, folder):
        return self.files.get(folder)

    def result_time(self, key):
        return self.tested.get(key)

    def write(self, key, text):
        self.written[key] = json.loads(text)


class FakeDatabase:
    def __init__(self, tables=3, newest=None, error=None):
        self.tables, self.newest, self.error = tables, newest, error
        self.restored, self.removed, self.identity = [], 0, None

    def start(self):
        pass

    def restore(self, name, identity):
        if self.error:
            raise TestFailed(self.error)
        self.restored.append(name)
        self.identity = identity

    def count_tables(self):
        return self.tables

    def query(self, text):
        return self.newest

    def remove(self):
        self.removed += 1


class RunnerTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.keys = Path(folder.name)
        self.write_key("alpha")

    def write_key(self, name, mode=0o600, text="# created\nAGE-SECRET-KEY-1ABC\n"):
        path = self.keys / name
        path.write_text(text)
        os.chmod(path, mode)

    def runner(self, storage, databases, *backups):
        self.logged = []
        config = Config(
            bucket="b", endpoint="", region="", every=timedelta(days=27), results="restore-test",
            keys_dir=self.keys, image="db-backup", backups=list(backups) or [backup()],
        )  # fmt: skip
        return Runner(config, storage, lambda item: databases[item.folder], lambda: NOW, self.logged.append)

    def run_one(self, database, storage=None, **changes):
        storage = storage or FakeStorage()
        failed = self.runner(storage, {"alpha/orders": database}, backup(**changes)).run()
        return failed, storage

    def recent(self, age=timedelta(hours=1)):
        return str((MADE - age).timestamp())

    def test_a_pass_is_recorded(self):
        database = FakeDatabase(newest=self.recent())

        failed, storage = self.run_one(database)

        self.assertEqual(failed, [])
        self.assertEqual(database.restored, ["1.dump.age"])
        self.assertEqual(database.removed, 1)
        result = storage.written["restore-test/alpha/orders/last.json"]
        self.assertEqual((result["file"], result["tables"]), ("alpha/orders/1.dump.age", 3))
        self.assertEqual(result["newest_data"], (MADE - timedelta(hours=1)).isoformat())

    def test_only_due_backups_are_tested(self):
        for name, tested, expected in (
            ("never", None, 1),
            ("28 days ago", NOW - timedelta(days=28), 1),
            ("10 days ago", NOW - timedelta(days=10), 0),
        ):
            with self.subTest(name):
                database = FakeDatabase(newest=self.recent())
                storage = FakeStorage(results={"restore-test/alpha/orders/last.json": tested})
                self.run_one(database, storage)
                self.assertEqual(len(database.restored), expected)

    def test_a_named_backup_is_tested_even_when_not_due(self):
        database = FakeDatabase(newest=self.recent())
        storage = FakeStorage(results={"restore-test/alpha/orders/last.json": NOW})

        self.runner(storage, {"alpha/orders": database}).run(["alpha/orders"])

        self.assertEqual(len(database.restored), 1)

    def test_an_unknown_name_is_refused(self):
        with self.assertRaisesRegex(ValueError, "alpha/ordrs"):
            self.runner(FakeStorage(), {}).run(["alpha/ordrs"])

    def test_what_fails_writes_no_result_and_removes_the_database(self):
        for name, database, message in (
            ("the restore", FakeDatabase(error="restore exited with 1"), "restore exited with 1"),
            ("no tables", FakeDatabase(tables=0, newest=self.recent()), "no tables"),
            ("nothing recent", FakeDatabase(newest=""), "no newest data"),
            ("null", FakeDatabase(newest="NULL"), "no newest data"),
            ("not a time", FakeDatabase(newest="yesterday"), "yesterday"),
            ("old data", FakeDatabase(newest=self.recent(timedelta(days=10))), "older than"),
        ):
            with self.subTest(name):
                failed, storage = self.run_one(database)
                self.assertEqual(failed, ["alpha/orders"])
                self.assertEqual(storage.written, {})
                self.assertEqual(database.removed, 1)
                self.assertRegex("\n".join(self.logged), message)

    def test_no_file_fails_before_a_database_starts(self):
        database = FakeDatabase()

        failed, _ = self.run_one(database, FakeStorage(newest={}))

        self.assertEqual((failed, database.removed), (["alpha/orders"], 0))

    def test_a_quiet_database_needs_only_its_tables(self):
        failed, storage = self.run_one(FakeDatabase(newest=None), recent=None, recent_within=None)

        self.assertEqual(failed, [])
        self.assertIsNone(storage.written["restore-test/alpha/orders/last.json"]["newest_data"])

    def test_one_failure_does_not_stop_the_others(self):
        storage = FakeStorage({"alpha/a": StoredFile("1.age", MADE), "alpha/b": StoredFile("1.age", MADE)})
        databases = {"alpha/a": FakeDatabase(error="broken"), "alpha/b": FakeDatabase(newest=self.recent())}

        failed = self.runner(storage, databases, backup("alpha/a"), backup("alpha/b")).run()

        self.assertEqual(failed, ["alpha/a"])
        self.assertEqual(list(storage.written), ["restore-test/alpha/b/last.json"])

    def test_an_unexpected_error_is_a_failed_test(self):
        class Broken(FakeDatabase):
            def count_tables(self):
                raise OSError("docker is gone")

        database = Broken()
        failed, _ = self.run_one(database)

        self.assertEqual((failed, database.removed), (["alpha/orders"], 1))
        self.assertIn("docker is gone", "\n".join(self.logged))

    def test_a_key_others_can_read_is_refused(self):
        self.write_key("alpha", mode=0o644)
        database = FakeDatabase(newest=self.recent())

        failed, _ = self.run_one(database)

        self.assertEqual((failed, database.restored), (["alpha/orders"], []))
        self.assertIn(str(self.keys / "alpha"), "\n".join(self.logged))

    def test_the_key_reaches_the_restore_and_never_the_log(self):
        database = FakeDatabase(newest=self.recent())

        self.run_one(database)

        self.assertIn("AGE-SECRET-KEY-1ABC", database.identity)
        self.assertNotIn("AGE-SECRET-KEY", "\n".join(self.logged))


if __name__ == "__main__":
    unittest.main()
