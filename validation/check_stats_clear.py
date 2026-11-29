"""Exercise the real CLI with isolated statistics paths and Linux terminals."""
import errno
import os
from pathlib import Path
import pty
import select
import subprocess
import sys
import tempfile
import time

binary = Path(sys.argv[1]).resolve()
mode = sys.argv[2]
assert mode in ("baseline", "candidate")
command = [str(binary), "stats", "clear"]
confirmation = b"Are you sure you want to clear all statistics? [y/N] "
diagnostic = b"use --yes for automation"


def environment(database):
    return {**os.environ, "TOKENLESS_STATS_DB": str(database), "TOKENLESS_SLS_ENABLED": "0"}


def read_pty(master, target=None):
    content = bytearray()
    deadline = time.monotonic() + 5
    while target is None or target not in content:
        ready, _, _ = select.select([master], [], [], max(0, deadline - time.monotonic()))
        assert ready, repr(content)
        try:
            data = os.read(master, 8192)
        except OSError as error:
            if error.errno == errno.EIO:
                break
            raise
        if not data:
            break
        content.extend(data)
    return bytes(content)


def run_terminal(database, reply):
    master, slave = pty.openpty()
    try:
        with subprocess.Popen(command, stdin=slave, stdout=slave, stderr=subprocess.PIPE,
                              env=environment(database)) as process:
            os.close(slave)
            slave = None
            try:
                assert confirmation in read_pty(master, confirmation)
                os.write(master, reply + b"\n")
                _, stderr = process.communicate(timeout=6)
                assert process.returncode == 0, stderr
                return read_pty(master)
            except BaseException:
                process.kill()
                raise
    finally:
        if slave is not None:
            os.close(slave)
        os.close(master)


with tempfile.TemporaryDirectory(prefix=".tokenless-clear-verify-", dir=Path.home()) as temp:
    root = Path(temp)
    database = root / "redirected" / "stats.db"
    target = root / "stdout.txt"
    with target.open("wb") as stream:
        result = subprocess.run(command, input=b"y\n", stdout=stream, stderr=subprocess.PIPE,
                                env=environment(database), timeout=6)
    assert result.returncode == 1 and diagnostic in result.stderr, result
    if mode == "baseline":
        assert database.is_file() and target.read_bytes() == confirmation
        print("Baseline reproduced both effects: created stats.db and wrote the prompt to redirected stdout.")
        sys.exit(0)

    assert target.read_bytes() == b"" and not database.parent.exists()
    database = root / "piped" / "stats.db"
    result = subprocess.run(command, input=b"y\n", capture_output=True, env=environment(database),
                            timeout=6)
    assert result.returncode == 1 and diagnostic in result.stderr and not result.stdout, result
    assert not database.parent.exists()

    database = root / "terminal_stdin" / "stats.db"
    master, slave = pty.openpty()
    try:
        result = subprocess.run(command, stdin=slave, capture_output=True,
                                env=environment(database), timeout=6)
        assert result.returncode == 1 and diagnostic in result.stderr and not result.stdout, result
        assert not database.parent.exists()
    finally:
        os.close(slave)
        os.close(master)

    database = root / "terminal_stdout" / "stats.db"
    master, slave = pty.openpty()
    try:
        result = subprocess.run(command, input=b"y\n", stdout=slave, stderr=subprocess.PIPE,
                                env=environment(database), timeout=6)
        assert result.returncode == 1 and diagnostic in result.stderr, result
        os.close(slave)
        slave = None
        assert read_pty(master) == b"" and not database.parent.exists()
    finally:
        if slave is not None:
            os.close(slave)
        os.close(master)

    database = root / "declined" / "stats.db"
    assert b"Cancelled." in run_terminal(database, b"n")
    assert not database.parent.exists()

    database = root / "accepted" / "stats.db"
    assert b"Statistics cleared." in run_terminal(database, b"Y")
    assert database.is_file()

    database = root / "explicit" / "stats.db"
    result = subprocess.run([*command, "--yes"], input=b"", capture_output=True,
                            env=environment(database), timeout=6)
    assert result.returncode == 0 and database.is_file(), result
    assert result.stdout == b"Statistics cleared.\n"

    help_result = subprocess.run([*command, "--help"], capture_output=True, check=True, timeout=6)
    assert b"Skip confirmation" in help_result.stdout
    print("Verified nonterminal refusal, terminal decline and confirmation, explicit --yes, and help.")
