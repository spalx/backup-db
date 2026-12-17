import json
from dataclasses import dataclass
from datetime import datetime

from restore_test.docker import docker

# Named here and read from this process's environment, so no value is on a command line.
CREDENTIALS = ("-e", "AWS_ACCESS_KEY_ID", "-e", "AWS_SECRET_ACCESS_KEY")


@dataclass(frozen=True)
class StoredFile:
    name: str
    made_at: datetime


# The bucket, through the backup image's aws client.
class Storage:
    def __init__(self, image: str, bucket: str, endpoint: str, region: str, network: str):
        self._bucket = bucket
        self._aws = (
            "run", "--rm", "-i", "--network", network, *CREDENTIALS,
            "-e", f"AWS_DEFAULT_REGION={region}", "-e", "AWS_EC2_METADATA_DISABLED=true",
            "--entrypoint", "aws", image, "--endpoint-url", endpoint,
        )  # fmt: skip

    def _list(self, prefix: str) -> list[dict]:
        answer = docker(
            *self._aws, "s3api", "list-objects-v2", "--bucket", self._bucket, "--prefix", prefix, "--output", "json"
        )
        return json.loads(answer or "{}").get("Contents") or []

    def newest(self, folder: str) -> StoredFile | None:
        files = [
            StoredFile(item["Key"].removeprefix(f"{folder}/"), datetime.fromisoformat(item["LastModified"]))
            for item in self._list(f"{folder}/")
        ]
        direct = [file for file in files if file.name and "/" not in file.name]
        return max(direct, key=lambda file: (file.made_at, file.name), default=None)

    def result_time(self, key: str) -> datetime | None:
        times = [item["LastModified"] for item in self._list(key) if item["Key"] == key]
        return datetime.fromisoformat(times[0]) if times else None

    def write(self, key: str, text: str) -> None:
        docker(*self._aws, "s3", "cp", "-", f"s3://{self._bucket}/{key}", stdin=text)
