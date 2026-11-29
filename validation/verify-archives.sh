#!/usr/bin/env bash
set -euo pipefail

stock=$1
candidate=$2
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
tag="ci-xz-${GITHUB_RUN_ID:-local}"
base_image="open-ebackup-xz-fixture:$tag"
missing="missing-$tag"

git hash-object --no-filters "$stock" | grep -Fx 9eea940c99d8c39f45fbb23c2e56cc79eab4d0e9
bash -n "$stock"
bash -n "$candidate"
test -x /usr/bin/xz

for version in stock candidate; do
    awk '/^function save_docker_xz\(/ || /^function saveall_docker\(/ { copy = 1 }
         /^function dispatchTask\(/ { exit }
         copy { print }' "${!version}" > "$root/$version-functions.sh"
done

mkdir "$root/data"
printf 'open-eBackup archive fixture\n' > "$root/data/fixture.txt"
tar -C "$root/data" -cf "$root/fixture.tar" fixture.txt
docker image import "$root/fixture.tar" "$base_image"
mapfile -t image_names < <(
    grep -E '(dee_list|dme_list|pm_list)=' "$stock" |
        grep -oE '[[:alnum:]_-]+:\$\{MS_IMAGE_TAG\}' | cut -d: -f1 | sort -u
)
test "${#image_names[@]}" -gt 20
for image in "${image_names[@]}"; do
    docker image tag "$base_image" "$image:$tag"
done

run_save() {
    local version=$1 module=$2 mode=$3 trial_dir=$4
    set +e
    set +o pipefail
    source "$root/$version-functions.sh"
    G_BASE_DIR=$trial_dir
    PRODUCT=EBackup
    PKG_NAME=fixture
    LAST_MS_TAG=$tag
    MS_IMAGE_TAG=$tag
    BUILD_MODULE=$module
    local listed_image=$base_image
    if [[ "$mode" == missing-image ]]; then
        MS_IMAGE_TAG=$missing
        listed_image="open-ebackup-xz-fixture:$missing"
        LAST_MS_TAG=$missing
    fi
    docker() {
        if [[ "$1" == images ]]; then
            printf 'REPOSITORY TAG IMAGE_ID\n%s %s fixture\n' \
                "${listed_image%:*}" "${listed_image##*:}"
        else
            command docker "$@"
        fi
    }
    xz() {
        if [[ "$mode" == compressor-error ]]; then
            cat > /dev/null
            return 8
        fi
        command xz "$@"
    }
    if [[ "$module" == all ]]; then
        saveall_docker 1.0.0
    else
        save_open_docker 1.0.0
    fi
}

for module in all system_dee system_dme system_pm; do
    for trial in stock-missing candidate-missing candidate-good candidate-compressor; do
        trial_dir="$root/$module/$trial"
        mkdir -p "$trial_dir/pkg"
        case "$trial" in
            stock-missing) version=stock; mode=missing-image ;;
            candidate-missing) version=candidate; mode=missing-image ;;
            candidate-good) version=candidate; mode=good ;;
            candidate-compressor) version=candidate; mode=compressor-error ;;
        esac
        status=0
        (run_save "$version" "$module" "$mode" "$trial_dir") > "$trial_dir/run.log" 2>&1 || status=$?
        mapfile -t outputs < <(find "$trial_dir/pkg/images" -mindepth 1 -maxdepth 1)
        case "$trial" in
            stock-missing)
                test "$status" -eq 0
                grep -F 'docker save success.' "$trial_dir/run.log"
                test "${#outputs[@]}" -eq 1
                test "${outputs[0]##*.}" = xz
                xz -t "${outputs[0]}"
                if xz -dc "${outputs[0]}" | tar -tf - > /dev/null 2>&1; then
                    printf 'Unexpected Docker tar archive for failed export\n' >&2
                    exit 1
                fi
                ;;
            candidate-good)
                test "$status" -eq 0
                grep -F 'docker save success.' "$trial_dir/run.log"
                test "${#outputs[@]}" -eq 1
                test "${outputs[0]##*.}" = xz
                xz -t "${outputs[0]}"
                mkdir "$trial_dir/extracted"
                xz -dc "${outputs[0]}" > "$trial_dir/archive.tar"
                tar -C "$trial_dir/extracted" -xf "$trial_dir/archive.tar" manifest.json
                python3 - "$trial_dir/extracted/manifest.json" "$tag" <<'PY'
import json
from pathlib import Path
import sys
manifest = json.loads(Path(sys.argv[1]).read_text())
tags = [tag for row in manifest for tag in (row.get("RepoTags") or [])]
assert tags and all(tag.endswith(":" + sys.argv[2]) for tag in tags), tags
PY
                ;;
            *)
                test "$status" -eq 1
                grep -F 'docker save xz failed' "$trial_dir/run.log"
                test "${#outputs[@]}" -eq 0
                ;;
        esac
        printf '%s %s passed\n' "$module" "$trial"
    done
done
