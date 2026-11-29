#!/usr/bin/env bash
set -euo pipefail

baseline=$1
candidate=$2
modules=$3
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
tag="release-${GITHUB_RUN_ID:-local}"
image="ebackup-selection-fixture:$tag"

git hash-object --no-filters "$baseline" | grep -Fx ddc680455daac9d37e1d1f42c9ed3ebc3fe8a1e9
mkdir "$root/data"
printf 'module packing fixture\n' > "$root/data/payload.txt"
tar -C "$root/data" -cf "$root/rootfs.tar" payload.txt
docker image import "$root/rootfs.tar" "$image"

declare -A expected
declare -a all_refs
while IFS=$'\t' read -r module entries; do
    read -ra image_names <<< "$entries"
    for name in "${image_names[@]}"; do
        ref="$name:$tag"
        docker image tag "$image" "$ref"
        all_refs+=("$ref")
        expected["$module"]+="$(printf '%s' "$ref")"$'\n'
    done
done < "$modules"
old="${all_refs[0]%:*}:$tag-old"
unrelated="unrelated-package-fixture:$tag"
for ref in "$old" "$unrelated"; do
    docker image tag "$image" "$ref"
    all_refs+=("$ref")
done

for file in baseline candidate; do
    bash -n "${!file}"
    awk '/^function / { copy = ($2 ~ /^(save_docker_xz|save_open_docker)\(/) }
         copy { print }' "${!file}" > "$root/$file.sh"
done

run_pack() {
    source "$root/$1.sh"
    BUILD_MODULE=$2
    local compressor=$3
    G_BASE_DIR=$4
    PRODUCT=EBackup
    PKG_NAME=fixture
    LAST_MS_TAG=$tag
    MS_IMAGE_TAG=$tag
    set +e
    set +u
    docker() {
        if [[ "$1" == images ]]; then
            printf '%s\n' 'REPOSITORY TAG IMAGE_ID'
            printf '%s\n' "${all_refs[@]}" | awk -F: '{print $1,$2,"fixture"}'
        else
            command docker "$@"
        fi
    }
    function [ {
        if [[ $1 == -f && $2 == /usr/bin/xz ]]; then
            [[ $compressor == xz ]]
        elif [[ $1 == -f && $2 == /usr/bin/pigz ]]; then
            [[ $compressor == pigz ]]
        else
            builtin [ "$@"
        fi
    }
    save_open_docker 1.0.0
}

assert_manifest() {
    local archive=$1 wanted=$2 output=$3
    case "$archive" in
        *.xz) xz -dc -- "$archive" > "$output" ;;
        *.gz) gzip -dc -- "$archive" > "$output" ;;
        *) return 1 ;;
    esac
    tar -xOf "$output" manifest.json | python3 -c '
import json
import sys
print("\n".join(sorted(tag for item in json.load(sys.stdin) for tag in item["RepoTags"])))
' | diff -u "$wanted" -
}

for file in baseline candidate; do
    for module in system_dee system_dme system_pm; do
        for compressor in xz pigz gzip; do
            trial="$root/$file-$module-$compressor"
            mkdir -p "$trial/pkg"
            (run_pack "$file" "$module" "$compressor" "$trial") > "$trial/run.log" 2>&1
            mapfile -t archives < <(find "$trial/pkg/images" -type f)
            test "${#archives[@]}" -eq 1
            if [[ "$compressor" == xz ]]; then
                test "${archives[0]##*/}" = EBackup_1.0.0_fixture.tar.xz
            else
                test "${archives[0]##*/}" = EBackup_1.0.0_image_X86_64.tar.gz
            fi
            if [[ "$file" == baseline && "$compressor" != xz ]]; then
                printf '%s\n' "${all_refs[@]}" | sort > "$trial/expected.txt"
            else
                printf '%s' "${expected[$module]}" | sort > "$trial/expected.txt"
            fi
            assert_manifest "${archives[0]}" "$trial/expected.txt" "$trial/export.tar"
            printf '%s %s %s passed\n' "$file" "$module" "$compressor"
        done
    done
done

for compressor in xz pigz gzip; do
    trial="$root/candidate-agent-$compressor"
    mkdir -p "$trial/pkg"
    (run_pack candidate system_agent "$compressor" "$trial") > "$trial/run.log" 2>&1
    test -z "$(find "$trial/pkg/images" -mindepth 1 -print -quit)"
    printf 'candidate system_agent %s passed\n' "$compressor"
done
