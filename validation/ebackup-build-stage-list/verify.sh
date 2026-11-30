#!/usr/bin/env bash
set -euo pipefail

baseline=$1
fixed=$2
combined=$3
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT

cwd="$root/cwd"
repo="$root/repo"
mkdir -p "$cwd" "$repo/src" "$repo/build"
touch "$cwd/env" "$repo/build/build_open_source_agent.sh"

run() {
    local label=$1 expected=$2 script=$3 code
    shift 3
    local output="$root/$label.log"
    if (cd "$cwd" && bash "$script" --repo "$repo" --out "$root/$label-out" "$@") >"$output" 2>&1; then
        code=0
    else
        code=$?
    fi
    if [[ "$code" != "$expected" ]]; then
        printf '%s returned %s, expected %s\n' "$label" "$code" "$expected" >&2
        cat "$output" >&2
        exit 1
    fi
}

run baseline-separators 0 "$baseline" --stage $' ,\t,\n '
grep -Fq '全部完成（0 个阶段）' "$root/baseline-separators.log"
run baseline-glob 0 "$baseline" --dry-run --stage '*'
grep -Fq '# stages=env' "$root/baseline-glob.log"

for variant in fixed combined; do
    script=$fixed
    if [[ "$variant" == combined ]]; then
        script=$combined
    fi

    run "$variant-separators" 2 "$script" --stage $' ,\t,\n '
    grep -Fq -- '--stage 至少需要指定一个阶段' "$root/$variant-separators.log"
    test ! -e "$root/$variant-separators-out"

    run "$variant-glob" 2 "$script" --stage '*'
    grep -Fq '未知阶段: *' "$root/$variant-glob.log"
    test ! -e "$root/$variant-glob-out"

    run "$variant-unknown" 2 "$script" --stage 'env,unknown'
    test ! -e "$root/$variant-unknown-out"

    run "$variant-mixed-list" 0 "$script" --dry-run --stage $'env, , agent \n env,'
    grep -Fxq '# stages=env agent env' "$root/$variant-mixed-list.log"
    test ! -e "$root/$variant-mixed-list-out"

    run "$variant-real-env" 0 "$script" --stage 'env'
    test -d "$root/$variant-real-env-out/Plugins/Linux"
    test -d "$root/$variant-real-env-out/ProtectManager"
    printf '%s: 5 stage-list cases passed\n' "$variant"
done
