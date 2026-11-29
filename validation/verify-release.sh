#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
unset PGAPPNAME PGOPTIONS PGDATABASE

bin=$1
root=$2
data="$root/pgdata"
export PGHOST="$root/socket" PGPORT=55556
mkdir -p "$PGHOST"

ivory() {
    local program=$1
    shift
    LD_LIBRARY_PATH="$bin/../lib" "$bin/$program" "$@"
}

ivory pg_verifybackup --version
ivory initdb -D "$data" -m pg -C normal --no-locale --auth=trust
printf 'checksum witness A\n' > "$data/validation_marker"
cat >> "$data/postgresql.conf" <<EOF
port = $PGPORT
ivorysql.port = 55557
listen_addresses = ''
unix_socket_directories = '$PGHOST'
EOF
ivory pg_ctl -D "$data" -l "$root/server.log" -w start
trap 'ivory pg_ctl -D "$data" -m fast -w stop' EXIT
for format in plain tar; do
    ivory pg_basebackup --format="$format" --checkpoint=fast --wal-method=stream         --pgdata="$root/$format"
done

python3 - "$root" <<'PY'
import copy
import io
import json
from pathlib import Path
import shutil
import sys
import tarfile

root = Path(sys.argv[1])
marker = "validation_marker"
for kind in ("plain", "tar"):
    source = root / kind
    manifest = json.loads((source / "backup_manifest").read_text())
    assert sum(entry["Path"] == marker for entry in manifest["Files"]) == 1
    for defect in ("content", "size"):
        target = root / f"{kind}-{defect}"
        shutil.copytree(source, target)
        if kind == "plain":
            path = target / marker
            old = path.read_bytes()
            changed = old.replace(b"witness A", b"witness B") if defect == "content" else old[:-1]
            assert changed != old
            path.write_bytes(changed)
        else:
            original = target / "base.tar"
            modified = target / "base.tmp"
            count = 0
            with tarfile.open(original) as src, tarfile.open(modified, "w") as dst:
                for member in src:
                    if member.name.removeprefix("./") != marker:
                        dst.addfile(member, src.extractfile(member) if member.isfile() else None)
                        continue
                    with src.extractfile(member) as payload:
                        old = payload.read()
                    changed = old.replace(b"witness A", b"witness B") if defect == "content" else old[:-1]
                    assert changed != old
                    entry = copy.copy(member)
                    entry.size = len(changed)
                    dst.addfile(entry, io.BytesIO(changed))
                    count += 1
            assert count == 1
            modified.replace(original)
PY

verify() {
    local label=$1 expected_status=$2 diagnostic=$3 status=0
    shift 3
    ivory pg_verifybackup "$@" > "$root/$label.log" 2>&1 || status=$?
    if [[ "$status" != "$expected_status" ]]; then
        cat "$root/$label.log"
        printf '%s: expected %s, got %s\n' "$label" "$expected_status" "$status" >&2
        return 1
    fi
    if [[ -n "$diagnostic" ]]; then
        grep -F 'validation_marker' "$root/$label.log"
        grep -Ei "$diagnostic" "$root/$label.log"
    fi
    printf '%s returned %s\n' "$label" "$status"
}

for format in plain tar; do
    options=()
    if [[ "$format" == tar ]]; then
        options+=(--no-parse-wal)
    fi
    verify "$format-good" 0 '' "${options[@]}" "$root/$format"
    verify "$format-content-default" 1 'checksum mismatch' "${options[@]}" "$root/$format-content"
    verify "$format-content-no-checksum" 0 '' "${options[@]}" --skip-checksums "$root/$format-content"
    verify "$format-size-no-checksum" 1 'size' "${options[@]}" --skip-checksums "$root/$format-size"
done
