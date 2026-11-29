#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
unset PGAPPNAME PGOPTIONS PGDATABASE

bin=$1
root=$2
data="$root/pgdata"
archive="$root/fixture.dump"
export PGHOST="$root/socket"
export PGPORT=55585
mkdir -p "$PGHOST"

ivory() {
    local program=$1
    shift
    LD_LIBRARY_PATH="$bin/../lib" "$bin/$program" "$@"
}

ivory pg_restore --version
ivory initdb -D "$data" -m pg -C normal --no-locale --auth=trust
cat >> "$data/postgresql.conf" <<EOF
port = $PGPORT
ivorysql.port = 55586
listen_addresses = ''
unix_socket_directories = '$PGHOST'
EOF
ivory pg_ctl -D "$data" -l "$root/server.log" -w start
trap 'ivory pg_ctl -D "$data" -m fast -w stop' EXIT

psql_fixture() {
    ivory psql -XAt --set=ON_ERROR_STOP=1 "$@"
}

for database in fixture_source fixture_continue fixture_exit fixture_transaction fixture_clean; do
    psql_fixture --dbname=postgres --command="CREATE DATABASE $database"
done
psql_fixture --dbname=fixture_source <<'SQL'
CREATE TABLE public.aa_before (id integer);
CREATE TABLE public.mm_conflict (id integer);
CREATE TABLE public.zz_after (id integer);
SQL
for database in fixture_continue fixture_exit fixture_transaction; do
    psql_fixture --dbname="$database" --command='CREATE TABLE public.mm_conflict (id bigint)'
done

ivory pg_dump --format=custom --schema-only --dbname=fixture_source --file="$archive"
ivory pg_restore --list "$archive" > "$root/toc.log"
for table in aa_before mm_conflict zz_after; do
    grep -E "^[0-9]+; .* TABLE public $table " "$root/toc.log"
done > "$root/table-order.list"
test "$(wc -l < "$root/table-order.list")" -eq 3

verify_restore() {
    local database=$1 expected_status=$2 expected_tables=$3 status=0 tables
    shift 3
    ivory pg_restore --use-list="$root/table-order.list" --no-owner \
        --dbname="$database" "$@" "$archive" > "$root/$database.log" 2>&1 || status=$?
    if [[ "$status" != "$expected_status" ]]; then
        cat "$root/$database.log" >&2
        return 1
    fi
    tables=$(psql_fixture --dbname="$database" --command="
        SELECT string_agg(tablename, ',' ORDER BY tablename)
        FROM pg_catalog.pg_tables
        WHERE schemaname = 'public'
          AND tablename IN ('aa_before', 'mm_conflict', 'zz_after')")
    [[ "$tables" == "$expected_tables" ]]
    printf '%s returned %s with tables %s.\n' "$database" "$status" "$tables"
}

verify_restore fixture_continue 1 aa_before,mm_conflict,zz_after
grep -F 'errors ignored on restore: 1' "$root/fixture_continue.log"
verify_restore fixture_exit 1 aa_before,mm_conflict --exit-on-error
verify_restore fixture_transaction 1 mm_conflict --single-transaction
verify_restore fixture_clean 0 aa_before,mm_conflict,zz_after
