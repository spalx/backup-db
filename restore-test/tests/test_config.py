import tempfile
import unittest
from datetime import timedelta
from pathlib import Path

from restore_test.config import ConfigError, load_config

STORAGE = """
[storage]
bucket = "backups"
endpoint = "https://storage.example.com"
region = "eu-central-1"
"""
ORDERS = """
[[backups]]
folder = "alpha/orders"
type = "postgres"
image = "postgres:18"
key = "alpha"
recent = "select extract(epoch from max(created_at)) from orders"
recent_within = "2d"
"""


def load(text):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "config.toml"
        path.write_text(text)
        return load_config(path)


class ConfigTest(unittest.TestCase):
    def test_a_full_backup(self):
        config = load(STORAGE + ORDERS + 'server_args = ["-c", "work_mem=8MB"]\n')

        [backup] = config.backups
        self.assertEqual((backup.prefix, backup.database), ("alpha", "orders"))
        self.assertEqual((backup.type, backup.image, backup.key), ("postgres", "postgres:18", "alpha"))
        self.assertEqual(backup.recent_within, timedelta(days=2))
        self.assertEqual(backup.server_args, ("-c", "work_mem=8MB"))

    def test_defaults(self):
        config = load(STORAGE + ORDERS)

        self.assertEqual(config.every, timedelta(days=27))
        self.assertEqual(config.results, "restore-test")
        self.assertEqual(config.keys_dir, Path("/etc/restore-test/keys"))
        self.assertEqual(config.backups[0].server_args, ())

    def test_a_nested_folder_keeps_its_whole_prefix(self):
        [backup] = load(STORAGE + ORDERS.replace("alpha/orders", "alpha/eu/orders")).backups

        self.assertEqual((backup.prefix, backup.database), ("alpha/eu", "orders"))

    def test_a_backup_without_recent_data_says_why(self):
        text = STORAGE + ORDERS.split("recent =")[0] + 'no_recent = "changes a few times a year"\n'

        [backup] = load(text).backups

        self.assertIsNone(backup.recent)

    def test_what_is_refused(self):
        without_recent = ORDERS.split("recent =")[0]
        for name, text, message in (
            ("neither recent nor a reason", without_recent, "alpha/orders"),
            ("both", ORDERS + 'no_recent = "quiet"\n', "alpha/orders"),
            ("recent without its age", ORDERS.replace('recent_within = "2d"', ""), "recent_within"),
            ("an unknown type", ORDERS.replace('"postgres"', '"oracle"'), "oracle"),
            ("an unknown setting", ORDERS + "retries = 3\n", "retries"),
            ("no key", ORDERS.replace('key = "alpha"', ""), "key"),
            ("a key that is a path", ORDERS.replace('key = "alpha"', 'key = "../alpha"'), "../alpha"),
            ("a folder with no prefix", ORDERS.replace("alpha/orders", "orders"), "orders"),
            ("a bad duration", ORDERS.replace('"2d"', '"two"'), "two"),
            ("the same folder twice", ORDERS + ORDERS, "alpha/orders"),
            ("no backups", "", "backups"),
        ):
            with self.subTest(name), self.assertRaisesRegex(ConfigError, message):
                load(STORAGE + text)


if __name__ == "__main__":
    unittest.main()
