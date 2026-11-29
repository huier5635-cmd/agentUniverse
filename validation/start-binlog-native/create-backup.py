"""Create the recovery fixture using the exact launch function from PR 711."""

import ast
import logging
import os
from pathlib import Path
import shlex
import sys
from types import SimpleNamespace

import pexpect


def main():
    source = Path(sys.argv[1])
    tree = ast.parse(source.read_bytes(), filename=str(source))
    [function] = [
        member for member in tree.body
        if isinstance(member, ast.FunctionDef) and member.name == "exec_cmd_spawn"
    ]
    scope = {
        "os": os,
        "pexpect": pexpect,
        "log": logging.getLogger("physical-backup"),
        "CMDResultInt": SimpleNamespace(
            SUCCESS=SimpleNamespace(value=0), FAILED=SimpleNamespace(value=1)
        ),
    }
    exec(compile(ast.Module(body=[function], type_ignores=[]), str(source), "exec"), scope)

    parent_path = "/fixture/parent-library-path"
    child_path = "/fixture/backup-library-path"
    os.environ["LD_LIBRARY_PATH"] = parent_path
    command = shlex.join([
        "docker", "exec", "-it", "--env", "LD_LIBRARY_PATH", "pitr-xtra", "/bin/sh", "-ec",
        'printf "Backup LD_LIBRARY_PATH=%s\\n" "$LD_LIBRARY_PATH"; exec xtrabackup "$@"',
        "backup-fixture", "--backup", "--user=root", "--password",
        "--socket=/var/run/mysqld/mysqld.sock", "--datadir=/var/lib/mysql",
        "--target-dir=/backup/snapshot",
    ])
    code, output = scope["exec_cmd_spawn"](
        command, os.environ["PITR_TEST_PASSWORD"], library_path=child_path, xtrabackup_cmd=True
    )
    assert code == 0 and "completed OK!" in output, (code, output)
    assert f"Backup LD_LIBRARY_PATH={child_path}" in output, output
    assert os.environ["LD_LIBRARY_PATH"] == parent_path
    print("Created physical backup through the patched launcher, with the parent environment intact.")


if __name__ == "__main__":
    main()
