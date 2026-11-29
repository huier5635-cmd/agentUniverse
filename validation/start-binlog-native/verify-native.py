import ast
from datetime import datetime
import locale
import logging
import os
from pathlib import Path
import platform
import re
import shlex
import subprocess
import sys
import time
from types import SimpleNamespace


class RestoreError(Exception):
    pass


def load_methods(path, names, scope, owner=None):
    tree = ast.parse(path.read_bytes(), filename=str(path))
    if owner:
        tree = next(node for node in tree.body if isinstance(node, ast.ClassDef) and node.name == owner)
    methods = [node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name in names]
    assert {method.name for method in methods} == set(names)
    for method in methods:
        method.decorator_list = []
    exec(compile(ast.Module(body=methods, type_ignores=[]), str(path), 'exec'), scope)


def run_variant(source, helpers, common, fixture, port, password, copy_id):
    logger = logging.getLogger('native-restore')
    scope = dict(os=os, locale=locale, logging=logging, platform=platform, shlex=shlex,
                 subprocess=subprocess, re=re, datetime=datetime, time=time, log=logger,
                 ErrCodeException=RestoreError, MySQLErrorCode=SimpleNamespace(SYSTEM_ERROR='restore failed'))
    load_methods(common, ['execute_cmd'], scope)
    execute_cmd = scope['execute_cmd']
    calls = []

    def record_replay(command):
        code, output, stderr = execute_cmd(command, encoding='utf-8', timeout=35)
        calls.append((code, bool(stderr)))
        return code, output, stderr

    scope['execute_cmd'] = record_replay
    load_methods(helpers, ['parse_time_stamp', 'parse_xtrabackup_info', 'parse_log_meta',
                           'convert_to_timestamp', 'parse_num', 'get_bin_log_names',
                           'convert_restore_binlog_files_str'], scope)
    names = ['exec_restore', 'get_log_restore_files', 'get_bin_log_copy_dir', 'filter_related_binlog_dirs']
    load_methods(source, names, scope, owner='LogRestore')
    restore = type('PhysicalFixtureRestore', (), {name: scope[name] for name in names})()
    restore.param = SimpleNamespace(origin_log_path=str(fixture / 'archive'), restore_copy_id=copy_id,
                                    restore_time_stamp=os.environ['PITR_CUTOFF'],
                                    restore_copy_path=str(fixture / 'backup'), user='root', port=port,
                                    mysql_ip='127.0.0.1', pass_wd=password)
    restore.database = 'pitr_fixture'
    restore.pre_log_restore = lambda: None
    restore.get_skip_gtids_cmd = lambda: '--skip-gtids'
    restore.get_log_comm = lambda: 'synthetic physical fixture'
    coordinate = scope['parse_xtrabackup_info'](fixture / 'backup/xtrabackup_info')
    selected = restore.get_log_restore_files(scope['convert_to_timestamp'](coordinate['end_time']),
                                             coordinate['binlog_filename'])
    try:
        restore.exec_restore()
    except RestoreError:
        succeeded = False
    else:
        succeeded = True
    return selected, succeeded, calls


def main():
    baseline, patched, helpers, common = map(Path, sys.argv[1:])
    fixture = Path(os.environ['PITR_FIXTURE']).resolve()
    archive = fixture / 'archive'
    first = archive / 'older' / os.environ['PITR_FIRST']
    second = archive / 'newer/mysql_fixture_serial' / os.environ['PITR_SECOND']
    port = int(os.environ['PITR_CLIENT_PORT'])
    password = os.environ['PITR_TEST_PASSWORD']

    def sql(statement):
        return subprocess.check_output(
            ['mysql', '-uroot', '-h127.0.0.1', f'-P{port}', '--batch', '--skip-column-names', '-e', statement],
            text=True, timeout=15, env={**os.environ, 'MYSQL_PWD': password},
        ).strip()

    select_rows = 'SELECT GROUP_CONCAT(id ORDER BY id) FROM pitr_fixture.events'
    assert sql(select_rows) == '0'
    original_meta = (archive / 'snapshot.meta').read_text(encoding='utf-8')
    first_window, *_ = original_meta.splitlines()
    assert first_window.startswith('older;')
    (archive / 'first-only.meta').write_text(first_window + '\n', encoding='utf-8')
    variants = [('baseline', baseline), ('patched', patched)]
    for label, source in variants:
        sql('DELETE FROM pitr_fixture.events WHERE id > 0')
        selected, success, calls = run_variant(source, helpers, common, fixture, port, password, 'first-only')
        rows = sql(select_rows)
        assert selected == (True, [str(first)]) and success and rows == '0,1', (label, selected, success, rows)
        assert len(calls) == 1 and calls[0][0] == '0', (label, calls)
        print(f'{label}, valid start: {len(calls)} real replay, rows={rows}', flush=True)

    first.rename(fixture / 'saved-start-binlog')
    sql('DELETE FROM pitr_fixture.events WHERE id > 0')
    for label, source in variants:
        selected, success, calls = run_variant(source, helpers, common, fixture, port, password, 'snapshot')
        rows = sql(select_rows)
        if label == 'baseline':
            assert selected == (True, [str(second)]) and success and len(calls) == 1, (selected, success, calls)
            assert rows == '0', rows
        else:
            assert selected == (False, []) and not success and not calls and rows == '0', (selected, success, calls, rows)
        print(f'{label}, missing start: reported_success={success}, real_replays={len(calls)}, rows={rows}',
              flush=True)


if __name__ == '__main__':
    main()
