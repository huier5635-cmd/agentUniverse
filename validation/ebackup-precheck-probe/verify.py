"""Run the production precheck with deterministic read-only listener probes."""

import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory


PORT = "45081"
SS_LISTENER = f"LISTEN 0 128 0.0.0.0:{PORT} 0.0.0.0:*"
NETSTAT_LISTENER = f"tcp 0 0 0.0.0.0:{PORT} 0.0.0.0:* LISTEN"
TOOLS = (
    "awk", "basename", "bash", "cat", "curl", "cut", "date", "df", "find", "findmnt",
    "getconf", "getent", "grep", "gzip", "head", "hostname", "id", "nproc", "sed",
    "sysctl", "systemctl", "tar", "tr", "uname",
)


def check(script, ss, netstat, expected, expected_calls, detail=None):
    with TemporaryDirectory() as directory:
        path = Path(directory)
        for tool in TOOLS:
            executable = shutil.which(tool)
            if executable:
                (path / tool).symlink_to(executable)
        for name, response in (("ss", ss), ("netstat", netstat)):
            if response is None:
                continue
            code, output = response
            executable = path / name
            executable.write_text(
                f'#!/bin/sh\nprintf "%s\\n" {name} >> "$PROBE_TRACE"\n'
                f"printf '%s' {shlex.quote(output)}\nexit {code}\n"
            )
            executable.chmod(0o755)
        trace = path / "trace"
        trace.touch()
        result = subprocess.run(
            ["/bin/bash", script, "--min-disk-gb", "1", "--ports", PORT, "--format", "json"],
            env={**os.environ, "PATH": str(path), "PROBE_TRACE": str(trace)},
            capture_output=True, text=True, check=False, timeout=25,
        )
        try:
            items = json.loads(result.stdout)["items"]
        except json.JSONDecodeError as error:
            raise AssertionError((script, result.returncode, result.stdout, result.stderr)) from error
        [port] = [item for item in items if item["id"] == "ports"]
        assert port["status"] == expected, (script, port, expected, result.stderr)
        assert trace.read_text().splitlines() == expected_calls, (script, trace.read_text())
        if detail:
            assert detail in port["detail"], (script, port, detail)
        if expected == "FAIL":
            assert result.returncode == 10, (script, result.returncode, result.stdout)
        return port["status"]


def main():
    baseline, candidate, combined = sys.argv[1:]
    cases = [
        ("ss fails without a fallback", (17, ""), None, "PASS", "FAIL", ["ss"], ["ss"], "查询 TCP"),
        ("netstat fails by itself", None, (18, ""), "PASS", "FAIL", ["netstat"], ["netstat"], "查询 TCP"),
        ("both fail", (17, ""), (18, ""), "PASS", "FAIL", ["ss"], ["ss", "netstat"], "查询 TCP"),
        ("fallback finds a listener", (17, ""), (0, NETSTAT_LISTENER), "PASS", "FAIL",
         ["ss"], ["ss", "netstat"], "端口已被占用"),
        ("fallback replaces partial output", (17, SS_LISTENER), (0, ""), "FAIL", "PASS",
         ["ss"], ["ss", "netstat"], "端口空闲"),
        ("empty successful ss", (0, ""), (18, ""), "PASS", "PASS", ["ss"], ["ss"], "端口空闲"),
        ("busy successful ss", (0, SS_LISTENER), (18, ""), "FAIL", "FAIL",
         ["ss"], ["ss"], "端口已被占用"),
        ("both probes absent", None, None, "SKIP", "SKIP", [], [], "缺少 ss/netstat"),
    ]
    for label, ss, netstat, old, new, old_calls, new_calls, detail in cases:
        check(baseline, ss, netstat, old, old_calls)
        check(candidate, ss, netstat, new, new_calls, detail)
        check(combined, ss, netstat, new, new_calls, detail)
        print(f"{label}: upstream={old}; fix={new}; combined={new}")

    multiple = SS_LISTENER + "\nLISTEN 0 128 0.0.0.0:45082 0.0.0.0:*\n"
    check(combined, (0, multiple), None, "FAIL", ["ss"], "端口已被占用")
    print("Combined result also finds a busy port in the first of multiple records.")


if __name__ == "__main__":
    main()
