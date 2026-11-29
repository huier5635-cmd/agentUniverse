import ast
from datetime import datetime
import logging
import os
from pathlib import Path
import re
import sys
from tempfile import TemporaryDirectory
import time
from types import SimpleNamespace


class RestoreError(Exception):
    pass


def load_functions(path, names, scope, owner=None):
    module = ast.parse(path.read_text(encoding='utf-8'), filename=str(path))
    if owner:
        module = next(node for node in module.body if isinstance(node, ast.ClassDef) and node.name == owner)
    functions = [node for node in module.body if isinstance(node, ast.FunctionDef) and node.name in names]
    assert set(names) == {node.name for node in functions}
    exec(compile(ast.Module(body=functions, type_ignores=[]), str(path), 'exec'), scope)


def create_fixture(root, options):
    snapshot = datetime(2026, 11, 30, 1)
    base = int(snapshot.timestamp())
    (root / 'xtrabackup_info').write_text(
        "end_time = " + snapshot.strftime('%Y-%m-%d %H:%M:%S') + "\n"
        "binlog_pos = filename 'mysql-bin.000005', position '158'\n", encoding='utf-8',
    )
    older = root / 'older' / 'mysql_nested_layout'
    newer = root / 'newer'
    older.mkdir(parents=True)
    newer.mkdir()
    for directory, names in ((older, options['older']), (newer, options['newer'])):
        for n in names:
            (directory / f'mysql-bin.{n:06d}').touch()
        (directory / 'mysql-bin.index').touch()
    if options['windows'] is not None:
        lines = [f'{name}; {base + start}~{base + end}' for name, start, end in options['windows']]
        (root / 'fixture.meta').write_text('\n'.join(lines) + '\n', encoding='utf-8')
    param = SimpleNamespace(origin_log_path=str(root), restore_copy_id='fixture',
                            restore_time_stamp=str(base + 900), restore_copy_path=str(root),
                            user='fixture', port=3306, mysql_ip='127.0.0.1', pass_wd='fixture-only')
    return param, base, older, newer


def exercise(path, helpers, root, options):
    commands = []

    def execute_cmd(command):
        commands.append(command)
        return '0', '', ''

    log = logging.getLogger('pitr-fixture')
    log.propagate = False
    log.addHandler(logging.NullHandler())
    scope = dict(os=os, re=re, time=time, datetime=datetime, log=log, execute_cmd=execute_cmd,
                 without_op_library=lambda: lambda f: f, ErrCodeException=RestoreError,
                 MySQLErrorCode=SimpleNamespace(SYSTEM_ERROR='system error'))
    methods = ['get_log_restore_files', 'get_bin_log_copy_dir', 'filter_related_binlog_dirs', 'exec_restore']
    load_functions(helpers, ['parse_time_stamp', 'parse_xtrabackup_info', 'parse_log_meta',
                            'convert_to_timestamp', 'parse_num', 'get_bin_log_names',
                            'convert_restore_binlog_files_str'], scope)
    load_functions(path, methods, scope, owner='LogRestore')
    restore = type('FixtureRestore', (), {name: scope[name] for name in methods})()
    restore.param, base, older, newer = create_fixture(root, options)
    restore.database = ''
    restore.pre_log_restore = lambda: None
    restore.get_skip_gtids_cmd = lambda: '--skip-gtids'
    restore.get_log_comm = lambda: 'fixture'
    selected = restore.get_log_restore_files(base, 'mysql-bin.000005')
    try:
        restore.exec_restore()
    except RestoreError:
        succeeded = False
    else:
        succeeded = True
    return selected, succeeded, commands, older, newer


if __name__ == '__main__':
    baseline, patched, helpers, scratch = map(Path, sys.argv[1:])
    scratch = scratch.resolve()
    windows = [('older', -300, 400), ('newer', 350, 1100)]
    scenarios = [
        ('overlap', dict(older=[4, 5, 6], newer=[6, 7], windows=windows)),
        ('missing-start', dict(older=[4], newer=[6, 7], windows=windows)),
        ('empty-selected-archives', dict(older=[], newer=[], windows=windows)),
        ('no-selected-archives', dict(older=[4], newer=[9], windows=[('older', -600, -1), ('newer', 999, 1500)])),
        ('missing-metadata', dict(older=[5], newer=[6], windows=None)),
    ]
    with TemporaryDirectory(prefix='verified-fixture-', dir=scratch) as temp:
        root = Path(temp).resolve()
        assert root.parent == scratch
        for version, path in [('baseline', baseline), ('patched', patched)]:
            for case, option in scenarios:
                location = root / version / case
                location.mkdir(parents=True)
                selected, success, calls, older, newer = exercise(path, helpers, location, option)
                if case == 'overlap':
                    expect = [str(older / 'mysql-bin.000005'), str(newer / 'mysql-bin.000006'),
                              str(newer / 'mysql-bin.000007')]
                    assert selected == (True, expect) and success
                    assert len(calls) == 3 and all(file in call for file, call in zip(expect, calls))
                elif case == 'missing-start' and version == 'baseline':
                    assert selected[0] and len(selected[1]) == 3 and success and len(calls) == 3
                elif case == 'no-selected-archives' or (case == 'empty-selected-archives' and version == 'baseline'):
                    assert selected == (True, []) and success and not calls
                else:
                    assert selected == (False, []) and not success and not calls
                print(f'{version} {case}: restore={success}, replay_commands={len(calls)}')
