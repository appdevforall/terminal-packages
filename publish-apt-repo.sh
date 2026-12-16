#!/usr/bin/env bash

set -euo pipefail

script=$(realpath "$0")
script_dir=$(dirname "$script")

. "$script_dir/common.sh"

# shellcheck source=r2-apt-repo.sh
. "$script_dir/r2-apt-repo.sh"

mkdir -p "$COTG_OUTPUT_DIR/aarch64" "$COTG_OUTPUT_DIR/arm"

r2_read_repo
[[ "$r2_published" == "true" ]] || scribe_info "Starting a new repository at $remote"

declare -A built_version built_files
shopt -s nullglob
for deb in "$COTG_OUTPUT_DIR"/aarch64/*.deb "$COTG_OUTPUT_DIR"/arm/*.deb; do
    key="$(dpkg-deb -f "$deb" Package)|$(dpkg-deb -f "$deb" Architecture)"
    built_version[$key]=$(dpkg-deb -f "$deb" Version)
    built_files[$key]+="$deb"$'\n'
done

while read -r _ path; do
    deb="$current/$path"
    name=$(dpkg-deb -f "$deb" Package)
    arch=$(dpkg-deb -f "$deb" Architecture)
    version=$(dpkg-deb -f "$deb" Version)
    key="$name|$arch"
    if [[ -n "${built_version[$key]:-}" ]]; then
        built="${built_version[$key]}"
        if dpkg --compare-versions "$built" gt "$version"; then
            scribe_info "Updating $name ($arch) $version -> $built"
            continue
        fi
        if dpkg --compare-versions "$built" lt "$version"; then
            echo "::warning title=$name::kept published $version ($arch), built $built is older"
        fi
        while IFS= read -r f; do
            [[ -n "$f" ]] && rm -f "$f"
        done <<< "${built_files[$key]}"
        unset "built_version[$key]"
    fi
    if [[ "$arch" == "arm" ]]; then
        cp -p "$deb" "$COTG_OUTPUT_DIR/arm/"
    else
        cp -p "$deb" "$COTG_OUTPUT_DIR/aarch64/"
    fi
done < "$listed"

for key in "${!built_version[@]}"; do
    scribe_info "Adding ${key%|*} (${key#*|}) ${built_version[$key]}"
done

"$script_dir/generate-apt-repo.sh"

r2_sign_index

scribe_info "Uploading to $remote"
s3 sync "$COTG_REPO_DIR/" "$remote/" --size-only --exclude '*' --include '*.deb'
r2_upload_index

scribe_ok "Published $(cat "$COTG_REPO_DIR"/dists/stable/main/binary-*/Packages | grep -c '^Package: ') packages to $remote"
