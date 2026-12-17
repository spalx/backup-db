import subprocess

_SHOWN_LINES = 6


class DockerError(Exception):
    pass


# Runs a docker command and returns what it printed. A failure carries the last lines of its errors.
def docker(*args: str, stdin: str | None = None, timeout: int = 120) -> str:
    try:
        done = subprocess.run(
            ["docker", *args],
            check=False,
            input=stdin,
            stdin=subprocess.DEVNULL if stdin is None else None,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        raise DockerError(f"docker {args[0]} took longer than {timeout} seconds") from None
    if done.returncode != 0:
        lines = (done.stderr or done.stdout).strip().splitlines()[-_SHOWN_LINES:]
        raise DockerError(f"docker {args[0]} exited with {done.returncode}: " + " / ".join(lines))
    return done.stdout
