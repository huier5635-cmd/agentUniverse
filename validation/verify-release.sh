#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

bin=$1
root=$2
data="$root/pgdata"
space="$root/tablespace"
export PGHOST="$root/socket"
export PGPORT=55557
mkdir -p "$PGHOST" "$space"

ivory() {
    local program=$1
    shift
    LD_LIBRARY_PATH="$bin/../lib" "$bin/$program" "$@"
}

ivory pg_checksums --version
ivory initdb -D "$data" -m pg -C normal --no-locale --auth=trust --data-checksums
cat >> "$data/postgresql.conf" <<EOF
port = $PGPORT
ivorysql.port = 55558
listen_addresses = ''
unix_socket_directories = '$PGHOST'
EOF
ivory pg_ctl -D "$data" -l "$root/server.log" -w start
trap 'ivory pg_ctl -D "$data" -m fast -w stop' EXIT

ivory psql -X --set=ON_ERROR_STOP=1 --dbname=postgres \
    -c 'CREATE DATABASE checksum_source'

ivory psql -X --set=ON_ERROR_STOP=1 --dbname=checksum_source <<'SQL'
CREATE TABLE public.checksum_fixture (id integer, padding text);
INSERT INTO public.checksum_fixture
SELECT n, repeat('a', 150) FROM generate_series(1, 1000) AS n;
VACUUM public.checksum_fixture;
SQL

ivory psql -X --set=ON_ERROR_STOP=1 --dbname=postgres --set="space_path=$space" <<'SQL'
CREATE TABLESPACE checksum_space LOCATION :'space_path';
CREATE DATABASE checksum_copy TEMPLATE checksum_source TABLESPACE checksum_space;
SQL

relation_path() {
    ivory psql -XAt --set=ON_ERROR_STOP=1 --dbname="$1" -F ' ' \
        -c "SELECT pg_relation_filenode('public.checksum_fixture'), pg_relation_filepath('public.checksum_fixture')"
}

read -r node source_path <<< "$(relation_path checksum_source)"
read -r copied_node copy_path <<< "$(relation_path checksum_copy)"
[[ "$node" =~ ^[0-9]+$ && "$node" == "$copied_node" ]]
[[ "$source_path" == base/* && "$copy_path" == pg_tblspc/* ]]
printf 'The source and copied databases use filenode %s at %s and %s.\n' \
    "$node" "$source_path" "$copy_path"
ivory pg_ctl -D "$data" -m fast -w stop
trap - EXIT

scanned_files() {
    sed -n 's/^Files scanned:[[:space:]]*//p' "$1"
}

ivory pg_checksums -D "$data" --check --filenode="$node" --verbose > "$root/match.log" 2>&1
grep -F -- "$source_path" "$root/match.log"
grep -F -e "$copy_path" -e "$(realpath "$data/$copy_path")" "$root/match.log"
count=$(scanned_files "$root/match.log")
[[ "$count" =~ ^[0-9]+$ && "$count" -ge 2 ]]

ivory pg_checksums -D "$data" -f "$node" > "$root/default.log"
[[ "$(scanned_files "$root/default.log")" == "$count" ]]

ivory pg_checksums -D "$data" --filenode=0 > "$root/no-match.log"
[[ "$(scanned_files "$root/no-match.log")" == 0 ]]
printf 'Selector 0 exited successfully with zero files scanned.\n'

expect_error() {
    local diagnostic=$1
    shift
    if ivory pg_checksums -D "$data" "$@" > "$root/argument-error.log" 2>&1; then
        printf 'Unexpectedly accepted %q\n' "$*" >&2
        exit 1
    fi
    grep -F -- "$diagnostic" "$root/argument-error.log"
}

for selector in "${node}_fsm" "${node}.1"; do
    expect_error "invalid value \"$selector\" for option -f/--filenode" "--filenode=$selector"
done

for mode in --enable --disable; do
    expect_error 'option -f/--filenode can only be used with --check' "$mode" "--filenode=$node"
done

printf 'Verified default and explicit check mode, %s matching files, one zero-file selection and four rejected arguments.\n' "$count"
