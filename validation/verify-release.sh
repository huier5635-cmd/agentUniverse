#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
unset PGDATA

bin=$1
root=$2
first="$root/cluster one"
second="$root/cluster two"
mkdir -p "$root"

ivory() {
    local program=$1
    shift
    LD_LIBRARY_PATH="$bin/../lib" "$bin/$program" "$@"
}

ivory pg_controldata --version
ivory pg_controldata --help > "$root/controldata-help.txt"
grep -F -- '[-D, --pgdata=]DATADIR' "$root/controldata-help.txt"
ivory initdb -D "$first" -m pg -C normal --no-locale --auth=trust
ivory initdb -D "$second" -m pg -C normal --no-locale --auth=trust

cluster_id() {
    ivory pg_controldata "$@" | sed -n 's/^Database system identifier:[[:space:]]*//p'
}
first_id=$(cluster_id "$first")
second_id=$(cluster_id "$second")
[[ "$first_id" =~ ^[0-9]+$ && "$second_id" =~ ^[0-9]+$ && "$first_id" != "$second_id" ]]

# Distinct identifiers prove which directory the program actually used.
[[ "$(PGDATA="$first" cluster_id)" == "$first_id" ]]
[[ "$(PGDATA="$first" cluster_id "$second")" == "$second_id" ]]
[[ "$(PGDATA="$first" cluster_id -D "$second")" == "$second_id" ]]
[[ "$(PGDATA="$first" cluster_id --pgdata="$second")" == "$second_id" ]]

expect_argument_error() {
    local diagnostic=$1
    shift
    if ivory pg_controldata "$@" > "$root/argument-error.txt" 2>&1; then
        printf 'Expected an argument error for %q\n' "$*" >&2
        exit 1
    fi
    grep -F -- "$diagnostic" "$root/argument-error.txt"
}

expect_argument_error 'no data directory specified'
expect_argument_error 'too many command-line arguments' -D "$first" "$first"
expect_argument_error 'too many command-line arguments' --pgdata="$second" "$second"
printf 'Confirmed PGDATA fallback, each explicit override and three argument errors.\n'
