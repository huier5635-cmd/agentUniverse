"""Recover a native MySQL backup using the upstream restore and file-selection methods."""

import argparse
import ast
from datetime import datetime
from enum import IntEnum
import logging
import os
from pathlib import Path
import re
import subprocess
from tempfile import NamedTemporaryFile
import time
from types import MethodType, SimpleNamespace
from unittest.mock import patch

import pexpect


class RestoreError(Exception):
    pass


class CMDResultInt(IntEnum):
    SUCCESS = 0
    FAILED = 1


def load_functions(path, names, scope, owner=None):
    tree = ast.parse(path.read_bytes(), filename=str(path))
    if owner:
        tree = next(node for node in tree.body if isinstance(node, ast.ClassDef) and node.name == owner)
    nodes = [node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name in names]
    assert {node.name for node in nodes} == set(names)
    for node in nodes:
        node.decorator_list = []
    exec(compile(ast.Module(body=nodes, type_ignores=[]), str(path), "exec"), scope)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("variant", choices=("pr40", "combined"))
    args = parser.parse_args()

    root = args.source / "src/AppPlugins/database/applications/mysql/src"
    fixture = Path(os.environ["PITR_FIXTURE"])
    port = int(os.environ["PITR_CLIENT_PORT"])
    password = os.environ["PITR_TEST_PASSWORD"]
    archive = fixture / "archive"
    first = archive / "older" / os.environ["PITR_FIRST"]
    second = archive / "newer/mysql_fixture_serial" / os.environ["PITR_SECOND"]

    def admin(statement):
        command = [
            "mysql", "-uroot", "-h127.0.0.1", f"-P{port}",
            "--batch", "--skip-column-names", "-e", statement,
        ]
        return subprocess.check_output(command, text=True, timeout=15, env={**os.environ, "MYSQL_PWD": password}).strip()

    def rows():
        return admin("SELECT GROUP_CONCAT(id ORDER BY id) FROM pitr_fixture.events")

    scope = {
        "os": os, "datetime": datetime, "re": re, "time": time, "log": logging.getLogger(__name__),
        "NamedTemporaryFile": NamedTemporaryFile, "pexpect": pexpect, "CMDResultInt": CMDResultInt,
        "MySQLErrorCode": SimpleNamespace(SYSTEM_ERROR="restore failed"), "ErrCodeException": RestoreError,
    }
    load_functions(root / "utils/restore_func.py", [
        "parse_time_stamp", "parse_xtrabackup_info", "parse_log_meta", "convert_to_timestamp",
        "parse_num", "get_bin_log_names", "convert_restore_binlog_files_str",
    ], scope)
    load_functions(root / "utils/common_func.py", ["exec_cmd_spawn"], scope)
    bound = ["filter_related_binlog_dirs", "get_bin_log_copy_dir", "get_log_restore_files", "exec_restore"]
    load_functions(root / "service/restore/log_restore.py", bound, scope, owner="LogRestore")

    task = SimpleNamespace(
        database="pitr_fixture",
        param=SimpleNamespace(
            restore_time_stamp=os.environ["PITR_CUTOFF"], restore_copy_path=str(fixture / "backup"),
            origin_log_path=str(archive), restore_copy_id="snapshot",
            user="root", port=port, mysql_ip="127.0.0.1", pass_wd=password,
        ),
        pre_log_restore=lambda: None, get_skip_gtids_cmd=lambda: "--skip-gtids",
        get_log_comm=lambda: "physical recovery fixture",
    )
    for name in bound:
        setattr(task, name, MethodType(scope[name], task))

    metadata = scope["parse_xtrabackup_info"](fixture / "backup/xtrabackup_info")
    assert metadata["binlog_filename"] == first.name
    assert 4 <= int(metadata["binlog_position"]) < first.stat().st_size
    assert task.get_log_restore_files(scope["convert_to_timestamp"](metadata["end_time"]), first.name) == (
        True, [str(first), str(second)],
    )
    print("Production discovery selected two real archive files in chronological order", flush=True)

    launches = []
    spawn = pexpect.spawn

    def record(command, *positional, **options):
        argv = options.get("args") or []
        assert password not in command and all(password not in a for a in argv)
        launches.append(command)
        return spawn(command, *positional, **options)

    def replay():
        launches.clear()
        with patch.object(pexpect, "spawn", record):
            try:
                task.exec_restore()
            except RestoreError:
                return False
        return True

    admin("DELETE FROM pitr_fixture.events WHERE id > 0")
    assert rows() == "0"
    os.environ["LD_LIBRARY_PATH"] = "/fixture/untouched-parent"
    if args.variant == "pr40":
        assert not replay() and rows() == "0,1" and len(launches) == 2, (rows(), len(launches))
        print("PR #40 replayed the first file; the second connection lost the temporary table", flush=True)
        return

    assert replay() and rows() == "0,1,2" and len(launches) == 1, (rows(), len(launches))
    assert os.environ["LD_LIBRARY_PATH"] == "/fixture/untouched-parent"
    assert not replay() and rows() == "0,1,2", "duplicate-key errors must propagate"
    admin("DELETE FROM pitr_fixture.events WHERE id > 0")
    first.rename(fixture / "saved-first-binlog")
    assert not replay() and rows() == "0" and not launches, "missing first archive must fail before launching MySQL"
    print("One session recovered ids 0,1,2 and excluded id 3 after cutoff")
    print("The parent library path stayed intact; duplicate-key and absent-first-log checks passed")


if __name__ == "__main__":
    main()
