#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
unset PGAPPNAME PGOPTIONS PGDATABASE

bin=$1
root=$2
data="$root/pgdata"
log="$root/server.log"
export PGHOST="$root/socket"
export PGPORT=55589
mkdir -p "$PGHOST"

ivory() {
    local program=$1
    shift
    LD_LIBRARY_PATH="$bin/../lib" "$bin/$program" "$@"
}

ivory initdb -D "$data" -m pg -C normal --no-locale --auth=trust
cat >> "$data/postgresql.conf" <<EOF
port = $PGPORT
ivorysql.port = 55590
listen_addresses = ''
unix_socket_directories = '$PGHOST'
log_statement = 'all'
log_line_prefix = '%d|%a| '
EOF
ivory pg_ctl -D "$data" -l "$log" -w start
trap 'ivory pg_ctl -D "$data" -m fast -w stop' EXIT
ivory psql -X --set=ON_ERROR_STOP=1 --dbname=postgres -c 'CREATE DATABASE fixture_admin'

verify_enumeration() {
    local tool=$1 expected=$2 previous
    shift 2
    previous=$(wc -l < "$log")
    if ! ivory "$tool" --all "$@" > "$root/command.log" 2>&1; then
        cat "$root/command.log" >&2
        return 1
    fi
    tail -n "+$((previous+1))" "$log" |
        grep -F "$expected|$tool|" |
        grep -Ei 'statement: SELECT .*pg_database'
}

verify_connection_error() {
    local tool=$1 database=$2
    shift 2
    if ivory "$tool" --all "$@" > "$root/command.log" 2>&1; then
        printf '%s unexpectedly accepted maintenance database %s\n' "$tool" "$database" >&2
        return 1
    fi
    grep -F "database \"$database\" is not currently accepting connections" "$root/command.log"
}

tools=(clusterdb reindexdb vacuumdb)
for tool in "${tools[@]}"; do
    ivory "$tool" --version
    verify_enumeration "$tool" postgres
done

admin() {
    ivory psql -XAt --set=ON_ERROR_STOP=1 --dbname=fixture_admin "$@"
}

admin -c 'ALTER DATABASE postgres WITH ALLOW_CONNECTIONS false'
[[ "$(admin -c "SELECT datallowconn FROM pg_database WHERE datname='postgres'")" == f ]]

for tool in "${tools[@]}"; do
    verify_enumeration "$tool" template1
    verify_connection_error "$tool" postgres --maintenance-db=postgres
    verify_enumeration "$tool" fixture_admin --maintenance-db=fixture_admin
done

admin -c 'ALTER DATABASE template1 WITH ALLOW_CONNECTIONS false'
for tool in "${tools[@]}"; do
    verify_connection_error "$tool" template1
done

printf 'Verified five maintenance database cases for each of three IvorySQL utilities.\n'
