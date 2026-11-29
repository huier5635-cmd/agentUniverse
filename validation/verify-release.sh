#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
unset PGDATA

bin=$1
root=$2
client="$bin/pg_controldata"
first="$root/cluster one"
second="$root/cluster two"
mkdir -p "$root"

"$client" --version
"$client" --help > "$root/controldata-help.txt"
grep -F -- '--pgdata=DATADIR' "$root/controldata-help.txt"
"$bin/initdb" -D "$first" -m pg -C normal --no-locale --auth=trust
"$bin/initdb" -D "$second" -m pg -C normal --no-locale --auth=trust

cluster_id() {
    "$client" "$@" | sed -n 's/^Database system identifier:[[:space:]]*//p'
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
    if "$client" "$@" > "$root/argument-error.txt" 2>&1; then
        printf 'Expected an argument error for %q\n' "$*" >&2
        exit 1
    fi
    grep -F -- "$diagnostic" "$root/argument-error.txt"
}

expect_argument_error 'no data directory specified'
expect_argument_error 'too many command-line arguments' -D "$first" "$first"
expect_argument_error 'too many command-line arguments' --pgdata="$second" "$second"
printf 'Confirmed PGDATA fallback, each explicit override and three argument errors.\n'
