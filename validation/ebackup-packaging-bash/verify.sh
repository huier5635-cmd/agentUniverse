#!/usr/bin/env bash
set -euo pipefail

baseline=$1
candidate=$2
root_script=build/package_open_source_final.sh
module_script=src/DPAProduct/CI/script/Package_100P.sh
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

# The runner must exercise a real interpreter difference.
sh -c 'test -z "${BASH_VERSION:-}"'

write_stage() {
    local root=$1 path=$2 stage=$3
    mkdir -p "$(dirname "$root/$path")"
    {
        printf '#!/bin/bash\nstage=%s\n' "$stage"
        cat <<'EOF'
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s requires Bash\n' "$stage" >&2
    exit 91
fi
set -euo pipefail
if [[ "$stage" == helm ]]; then
    [[ $# == 1 && $1 == OpenSource ]]
fi
printf '%s|%s|%s\n' "$stage" "${BUILD_MODULE:-}" "${PKG_NAME:-}" >> "$TRACE"
if [[ "$stage" == "$FAIL_STAGE" ]]; then
    exit 42
fi
EOF
    } > "$root/$path"
}

for variant in "$baseline" "$candidate"; do
    bash -n "$variant/$root_script"
    bash -n "$variant/$module_script"
    bash -n "$variant/src/DPAProduct/build/docker_helm_build.sh"
    bash -n "$variant/src/DPAProduct/build/package_open_final.sh"
done

make_fixture() {
    local source=$1 fixture=$2
    mkdir -p "$fixture/build" "$fixture/src/DPAProduct/CI/script" "$fixture/bin-artifacts"
    cp "$source/$root_script" "$fixture/$root_script"
    cp "$source/$module_script" "$fixture/$module_script"
    write_stage "$fixture" src/Infrastructure_OM/infrastructure/script/build_opensource.sh infrastructure
    write_stage "$fixture" src/ProtectManager/CI/script/build_opensource.sh protect-manager
    write_stage "$fixture" src/DataMoveEngine/build/build_opensource.sh data-mover
    write_stage "$fixture" src/DPAProduct/build/docker_helm_build.sh helm
    write_stage "$fixture" src/DPAProduct/build/package_open_final.sh final
}

run_entry() {
    local fixture=$1 fail_stage=${2:-}
    : > "$fixture/trace"
    TRACE="$fixture/trace" FAIL_STAGE="$fail_stage" releaseVersion=1.2.3 Version=1.2.3 \
        BUILD_MODULE= PKG_NAME= bash "$fixture/$root_script" "$fixture" "$fixture" "$fixture/bin-artifacts" \
        > "$fixture/run.log" 2>&1
}

make_fixture "$baseline" "$scratch/baseline"
if run_entry "$scratch/baseline"; then
    echo 'Stock top-level entry unexpectedly passed' >&2
    exit 1
fi
grep -Fx 'infrastructure requires Bash' "$scratch/baseline/run.log"
if TRACE="$scratch/baseline/trace" FAIL_STAGE= OPENSOURCE_BUILD=Y BUILD_MODULE=system_pm \
    releaseVersion=1.2.3 Version=1.2.3 bash "$scratch/baseline/$module_script" \
    > "$scratch/baseline/module.log" 2>&1; then
    echo 'Stock module entry unexpectedly passed' >&2
    exit 1
fi
grep -Fx 'helm requires Bash' "$scratch/baseline/module.log"

make_fixture "$candidate" "$scratch/candidate"
run_entry "$scratch/candidate" || { cat "$scratch/candidate/run.log" >&2; exit 1; }
diff -u - "$scratch/candidate/trace" <<'EOF'
infrastructure||
protect-manager||
data-mover||
helm|system_pm|MasterServer
final|system_pm|MasterServer
helm|system_dme|MediaServer
final|system_dme|MediaServer
EOF
echo 'Both supported modules reached the final packaging command in order.'

if run_entry "$scratch/candidate" helm; then
    echo 'A failed Helm stage was reported as successful' >&2
    exit 1
fi
test "$(tail -n 1 "$scratch/candidate/trace")" = 'helm|system_pm|MasterServer'
test "$(wc -l < "$scratch/candidate/trace")" -eq 4
echo 'A failed Helm stage stops the top-level build before final packaging.'
